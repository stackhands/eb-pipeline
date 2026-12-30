//! A site approves individual inputs. Each run consumes a verified private copy.
const std = @import("std");
const schema = @import("schema.zig");
const Allocator = std.mem.Allocator;
const Config = schema.SourceCache;
const File = schema.CacheFile;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn component(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or name[0] == '.') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_+@.,=~-", ch) == null) return false;
    }
    return true;
}

fn cleanPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfAny(u8, path, ":\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |p| if (p.len == 0 or eq(p, "..") or eq(p, ".")) return false;
    return true;
}

fn hasPart(path: []const u8, wanted: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (eq(p, wanted)) return true;
    return false;
}

fn below(path: []const u8, base: []const u8) bool {
    return std.mem.startsWith(u8, path, base) and (path.len == base.len or path[base.len] == '/');
}

pub fn validate(a: Allocator, cache: Config, paths: []const []const u8) Allocator.Error!?[]const u8 {
    if (!eq(cache.mode, "read-write") and !eq(cache.mode, "read-only") and !eq(cache.mode, "off")) return "mode must be off, read-only or read-write";
    if (!cleanPath(cache.root)) return "root must be an absolute directory with no empty, dot or parent components";
    if (!component(cache.tree)) return "expected one release identifier";
    if (!eq(cache.mode, "off")) {
        if (paths.len == 0 or !cleanPath(paths[0]) or !hasPart(paths[0], "{run_id}") or !hasPart(paths[0], "{target}"))
            return "the first source path needs an absolute private directory with separate {run_id} and {target} components";
        if (below(cache.root, paths[0])) return "the cache cannot be inside the private directory";
        for (paths) |path| {
            if (below(path, cache.root)) return "keep the cache and its views out of source_paths";
        }
        if (cache.files.len == 0) return "supply at least one reviewed input";
    }
    var names: std.StringHashMapUnmanaged(File) = .empty;
    defer names.deinit(a);
    var lengths: std.StringHashMapUnmanaged(u64) = .empty;
    defer lengths.deinit(a);
    for (cache.files) |file| {
        if (!component(file.recipe) or !std.mem.endsWith(u8, file.recipe, ".eb")) return "recipe must name one easyconfig ending in .eb";
        var parts = std.mem.splitScalar(u8, file.name, '/');
        var count: usize = 0;
        while (parts.next()) |part| {
            if (!component(part)) return "name must contain safe relative path components";
            count += 1;
        }
        if (count < 3 or count > 32) return "expected a relative EasyBuild path such as a/App/archive.tar.gz";
        if (file.sha256.len != 64) return "expected a 64 digit SHA-256";
        for (file.sha256) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return "expected a lowercase SHA-256";
        const name = try names.getOrPut(a, file.name);
        if (name.found_existing and !eq(name.value_ptr.sha256, file.sha256)) return "one name cannot identify different objects within a tree";
        name.value_ptr.* = file;
        const size = try lengths.getOrPut(a, file.sha256);
        if (size.found_existing and size.value_ptr.* != file.bytes) return "one object cannot have multiple lengths";
        size.value_ptr.* = file.bytes;
    }
    return null;
}

const zc = @import("zig_common");
const eb = @import("eb_common");
const stage = @import("staging.zig");
const linux = std.os.linux;
const sys = zc.sys;
const fs = zc.fsx;
const Fd = sys.fd_t;

fn owned(fd: Fd) !void {
    const st = try fs.fstat(fd);
    if (st.uid != sys.getuid() or st.mode & 0o022 != 0) return error.UnsafeWriterDirectory;
}

fn projectGroup(root: Fd) !?linux.gid_t {
    const st = try fs.fstat(root);
    return if (st.mode & 0o7777 == 0o2750) st.gid else null;
}

fn checkGroup(fd: Fd, gid: linux.gid_t) !void {
    const st = try fs.fstat(fd);
    if (st.uid != sys.getuid() or st.gid != gid or st.mode & 0o7777 != 0o2750)
        return error.UnsafeGroupDirectory;
}

// Publish a complete directory. A concurrent job must never see a parent
// whose group permissions still reflect the creating process's umask.
fn groupDirectory(dir: Fd, part: []const u8, gid: linux.gid_t) !void {
    const ts = eb.nowTimespec();
    var buf: [100]u8 = undefined;
    const tmp = try std.fmt.bufPrintSentinel(&buf, ".new-dir-{d}-{d}-{d}", .{ linux.getpid(), ts.sec, ts.nsec }, 0);
    if (eq(part, tmp)) return error.InvalidSourceDirectory;
    _ = try sys.call(linux.mkdirat, .{ dir, tmp.ptr, @as(linux.mode_t, 0o700) });
    var pending = true;
    defer if (pending) {
        sys.unlinkat(dir, tmp, sys.AT.REMOVEDIR) catch {};
    };
    const fd = try stage.openDirAt(dir, tmp);
    defer sys.close(fd);
    try owned(fd);
    if ((try fs.fstat(fd)).gid != gid) return error.UnsafeGroupDirectory;
    try sys.fchmod(fd, 0o2750);
    try checkGroup(fd, gid);
    try sys.fsync(fd);
    var z: [sys.path_max:0]u8 = undefined;
    _ = sys.call(linux.renameat2, .{ dir, tmp.ptr, dir, (try sys.z(&z, part)).ptr, linux.RENAME{ .NOREPLACE = true } }) catch |err| switch (err) {
        error.Exists => return,
        else => return err,
    };
    pending = false;
    try sys.fsync(dir);
}

const Parent = struct {
    fd: Fd,
    leaf: []const u8,

    fn open(root: Fd, name: []const u8, usage: enum { read, run, publish }) !Parent {
        var dir = try stage.openDirAt(root, ".");
        errdefer sys.close(dir);
        const create = usage != .read;
        if (create) try owned(dir);
        const group = if (usage == .publish) try projectGroup(dir) else null;
        var parts = std.mem.splitScalar(u8, name, '/');
        var part = parts.next().?;
        while (parts.next()) |next| {
            if (create and group == null) {
                var z: [sys.path_max:0]u8 = undefined;
                if (sys.call(linux.mkdirat, .{ dir, (try sys.z(&z, part)).ptr, @as(linux.mode_t, 0o750) })) |_| {
                    try sys.fsync(dir);
                } else |err| if (err != error.Exists) return err;
            }
            const child = stage.openDirAt(dir, part) catch |err| blk: {
                if (err != error.NotFound) return err;
                const gid = group orelse return err;
                try groupDirectory(dir, part, gid);
                break :blk try stage.openDirAt(dir, part);
            };
            sys.close(dir);
            dir = child;
            if (create) try owned(dir);
            if (group) |gid| try checkGroup(dir, gid);
            part = next;
        }
        return .{ .fd = dir, .leaf = part };
    }

    fn link(from: Parent, to: Parent) !void {
        var left: [sys.path_max:0]u8 = undefined;
        var right: [sys.path_max:0]u8 = undefined;
        _ = sys.call(linux.linkat, .{ from.fd, (try sys.z(&left, from.leaf)).ptr, to.fd, (try sys.z(&right, to.leaf)).ptr, @as(u32, 0) }) catch |err| {
            if (err == error.Exists) return;
            return err;
        };
        try sys.fsync(to.fd);
    }

    fn verify(self: Parent, file: File, out: ?Fd) !fs.Stat {
        const fd = try stage.openSource(self.fd, self.leaf);
        defer sys.close(fd);
        const st = try fs.fstat(fd);
        if (!st.isReg() or st.size != file.bytes) return error.InvalidSourceSizeOrType;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [64 * 1024]u8 = undefined;
        var remaining = file.bytes;
        while (remaining > 0) {
            const n = try sys.read(fd, buf[0..@min(buf.len, remaining)]);
            if (n == 0) return error.UnexpectedEndOfFile;
            remaining -= n;
            hasher.update(buf[0..n]);
            if (out) |writer| try sys.writeAll(writer, buf[0..n]);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        if (!eq(&std.fmt.bytesToHex(digest, .lower), file.sha256)) return error.SourceDigestMismatch;
        if (!stage.unchanged(st, try fs.statAt(self.fd, self.leaf, false))) return error.SourceChanged;
        return st;
    }

    fn verifyPrivate(self: Parent, file: File) !fs.Stat {
        const st = try self.verify(file, null);
        if (st.uid != sys.getuid() or st.nlink != 1) return error.UnsafePrivateSource;
        return st;
    }

    fn copy(self: Parent, file: File, dest: Fd, name: []const u8, mode: linux.mode_t) !fs.Stat {
        const target = try Parent.open(dest, name, if (mode == 0o440) .publish else .run);
        defer sys.close(target.fd);
        if (target.verify(file, null)) |old| return old else |err| if (err != error.NotFound) return err;
        const ts = eb.nowTimespec();
        var buf: [100]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&buf, ".partial-{d}-{d}-{d}", .{ linux.getpid(), ts.sec, ts.nsec });
        const fd = try sys.openat(target.fd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
        defer sys.unlinkat(target.fd, tmp, 0) catch {};
        {
            defer sys.close(fd);
            _ = try self.verify(file, fd);
            try sys.fchmod(fd, mode);
            try sys.fsync(fd);
        }
        try Parent.link(.{ .fd = target.fd, .leaf = tmp }, target);
        return target.verify(file, null);
    }
};

fn find(root: Fd, name: []const u8) !?Parent {
    const p = Parent.open(root, name, .read) catch |err| {
        if (err == error.NotFound) return null;
        return err;
    };
    _ = fs.statAt(p.fd, p.leaf, false) catch |err| {
        sys.close(p.fd);
        if (err == error.NotFound) return null;
        return err;
    };
    return p;
}

fn objectName(a: Allocator, file: File) ![]const u8 {
    return std.fmt.allocPrint(a, "objects/sha256/{s}/{s}", .{ file.sha256[0..2], file.sha256 });
}

pub const Cache = struct {
    tree: []const u8,
    can_publish: bool,
    root: Fd,
    private: Fd,
    fallbacks: []const []const u8,
    index: std.StringHashMapUnmanaged(std.ArrayList(File)) = .empty,

    pub fn open(a: Allocator, config: Config, paths: []const []const u8, build_type: []const u8) !?Cache {
        if (eq(config.mode, "off")) return null;
        const can_publish = eq(config.mode, "read-write") and for (config.publish_for) |name| {
            if (eq(build_type, name)) break true;
        } else false;
        const root = try stage.openDirAt(fs.cwd, config.root);
        errdefer sys.close(root);
        if (can_publish) try owned(root);
        const private = try stage.openDirAt(fs.cwd, paths[0]);
        errdefer sys.close(private);
        try owned(private);
        const first = try fs.fstat(private);
        const shared = try fs.fstat(root);
        if (first.dev == shared.dev and first.ino == shared.ino) return error.SharedDownloadDirectory;
        var cache_buf: [sys.path_max]u8 = undefined;
        var path_buf: [sys.path_max]u8 = undefined;
        const managed = try fs.realpathFd(root, &cache_buf);
        const run = try fs.realpathFd(private, &path_buf);
        if (below(run, managed) or below(managed, run)) return error.SharedDownloadDirectory;
        for (paths[1..]) |path| {
            const fallback = stage.openDirAt(fs.cwd, path) catch |err| {
                if (err == error.NotFound) continue;
                return err;
            };
            defer sys.close(fallback);
            if (below(try fs.realpathFd(fallback, &path_buf), managed)) return error.SharedDownloadDirectory;
        }
        var cache: Cache = .{ .tree = config.tree, .can_publish = can_publish, .root = root, .private = private, .fallbacks = paths[1..] };
        for (config.files) |file| {
            const group = try cache.index.getOrPut(a, file.recipe);
            if (!group.found_existing) group.value_ptr.* = .empty;
            try group.value_ptr.append(a, file);
        }
        return cache;
    }

    pub fn close(self: *const Cache) void {
        sys.close(self.private);
        sys.close(self.root);
    }

    fn restore(self: *const Cache, a: Allocator, file: File) !void {
        if (try find(self.private, file.name)) |src| {
            defer sys.close(src.fd);
            _ = try src.verifyPrivate(file);
            return;
        }
        if (try find(self.root, try objectName(a, file))) |src| {
            defer sys.close(src.fd);
            _ = try src.copy(file, self.private, file.name, 0o400);
            return;
        }
        for (self.fallbacks) |path| {
            const root = stage.openDirAt(fs.cwd, path) catch |err| {
                if (err == error.NotFound) continue;
                return err;
            };
            defer sys.close(root);
            if (try find(root, file.name)) |src| {
                defer sys.close(src.fd);
                _ = try src.copy(file, self.private, file.name, 0o400);
                return;
            }
        }
    }

    fn verifyFetch(self: *const Cache, incoming: Fd, file: File) !void {
        if (try find(incoming, file.name)) |download| {
            defer sys.close(download.fd);
            _ = try download.verifyPrivate(file);
            return;
        }
        const existing = try Parent.open(self.private, file.name, .read);
        defer sys.close(existing.fd);
        _ = try existing.verifyPrivate(file);
    }

    // Check the entire selection before promoting even its first download.
    // A failed check leaves only the disposable staging directory to clear.
    pub fn checkFetch(self: *const Cache, a: Allocator, recipes: []const []const u8, dir: []const u8) Allocator.Error!?[]u8 {
        const incoming = stage.openDirAt(fs.cwd, dir) catch |err|
            return try std.fmt.allocPrint(a, "source cache staging: {s}", .{@errorName(err)});
        defer sys.close(incoming);
        for (recipes) |recipe| {
            const files = self.index.get(std.fs.path.basename(recipe)) orelse continue;
            for (files.items) |file| {
                self.verifyFetch(incoming, file) catch |err|
                    return try std.fmt.allocPrint(a, "source cache fetch for {s} ({s}): {s}", .{ file.name, file.recipe, @errorName(err) });
            }
        }
        return null;
    }

    fn publish(self: *const Cache, a: Allocator, file: File) !void {
        const src = try Parent.open(self.private, file.name, .read);
        defer sys.close(src.fd);
        const local = try src.verifyPrivate(file);
        if (!self.can_publish) return;
        const path = try objectName(a, file);
        const stored = try src.copy(file, self.root, path, 0o440);
        if (stored.mode & 0o777 != 0o440 or stored.uid != sys.getuid() or
            (stored.dev == local.dev and stored.ino == local.ino)) return error.UnsafeObject;
        if (try projectGroup(self.root)) |gid| {
            if (stored.gid != gid) return error.UnsafeObject;
        }
        const object = try Parent.open(self.root, path, .read);
        defer sys.close(object.fd);
        const view = try Parent.open(self.root, try std.fmt.allocPrint(a, "views/{s}/{s}", .{ self.tree, file.name }), .publish);
        defer sys.close(view.fd);
        try object.link(view);
        if (!stage.unchanged(stored, try fs.statAt(view.fd, view.leaf, false))) return error.SourceNameConflict;
    }

    pub fn apply(self: *const Cache, a: Allocator, recipes: []const []const u8, action: enum { restore, publish }) Allocator.Error!?[]u8 {
        for (recipes) |recipe| {
            const files = self.index.get(std.fs.path.basename(recipe)) orelse continue;
            for (files.items) |file| {
                const result = switch (action) {
                    .restore => self.restore(a, file),
                    .publish => self.publish(a, file),
                };
                result catch |err| return try std.fmt.allocPrint(a, "source cache {s} for {s} ({s}): {s}", .{ @tagName(action), file.name, file.recipe, @errorName(err) });
            }
        }
        return null;
    }
};

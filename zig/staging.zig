//! Staged source downloads for the sources phase, guarded by POSIX record
//! locks (`F_SETLK`) so cluster filesystems clean up crashed runs cleanly
//! (parity port of `src/staging.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const STAGING_DIR = ".eb-pipeline-staging";

/// A staging lock stem is one path component. `..`, a leading dot, or a
/// slash would remove something outside the staging directory.
fn reapStem(stem: []const u8) bool {
    if (stem.len == 0 or stem.len > 255 or stem[0] == '.') return false;
    if (std.mem.eql(u8, stem, ".") or std.mem.eql(u8, stem, "..")) return false;
    for (stem) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

fn relComponentsOk(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    var any = false;
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.indexOfScalar(u8, seg, 0) != null) return false;
        any = true;
    }
    return any;
}

fn openDirAt(dir: zc.sys.fd_t, name: []const u8) zc.sys.Error!zc.sys.fd_t {
    return zc.sys.openat(dir, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
}

fn ensureDirAt(dir: zc.sys.fd_t, name: []const u8) zc.sys.Error!zc.sys.fd_t {
    var zbuf: [zc.sys.path_max:0]u8 = undefined;
    const zp = try zc.sys.z(&zbuf, name);
    _ = zc.sys.call(linux.mkdirat, .{ dir, zp.ptr, @as(linux.mode_t, 0o755) }) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
    return openDirAt(dir, name);
}

/// Move `rel` from `src_root` onto `dst_root` without following a directory
/// entry. An existing destination name is left in place.
fn moveRel(src_root: zc.sys.fd_t, dst_root: zc.sys.fd_t, rel: []const u8) zc.sys.Error!void {
    if (!relComponentsOk(rel)) return error.InvalidArgument;
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const base = if (slash) |s| rel[s + 1 ..] else rel;
    var parent_rel: []const u8 = if (slash) |s| rel[0..s] else "";
    var src = src_root;
    var dst = dst_root;
    var src_owned = false;
    var dst_owned = false;
    defer if (src_owned) zc.sys.close(src);
    defer if (dst_owned) zc.sys.close(dst);
    while (parent_rel.len > 0) {
        const cut = std.mem.indexOfScalar(u8, parent_rel, '/') orelse parent_rel.len;
        const comp = parent_rel[0..cut];
        const next_src = try openDirAt(src, comp);
        const next_dst = ensureDirAt(dst, comp) catch |err| {
            zc.sys.close(next_src);
            return err;
        };
        if (src_owned) zc.sys.close(src);
        if (dst_owned) zc.sys.close(dst);
        src = next_src;
        dst = next_dst;
        src_owned = true;
        dst_owned = true;
        parent_rel = if (cut == parent_rel.len) "" else parent_rel[cut + 1 ..];
    }
    var za: [zc.sys.path_max:0]u8 = undefined;
    var zb: [zc.sys.path_max:0]u8 = undefined;
    const zfrom = try zc.sys.z(&za, base);
    const zto = try zc.sys.z(&zb, base);
    _ = try zc.sys.call(linux.renameat2, .{ src, zfrom.ptr, dst, zto.ptr, linux.RENAME{ .NOREPLACE = true } });
}

fn tryLock(fd: zc.sys.fd_t) zc.sys.Error!void {
    var fl: linux.Flock = std.mem.zeroes(linux.Flock);
    fl.type = linux.F.WRLCK;
    fl.whence = linux.SEEK.SET;
    fl.start = 0;
    fl.len = 0;
    fl.pid = 0;
    _ = try zc.sys.call(linux.fcntl, .{ fd, linux.F.SETLK, @intFromPtr(&fl) });
}

fn collect(a: Allocator, parent: []const u8, notes: *std.ArrayList([]u8)) void {
    const names = eb.listDirNames(a, parent) catch return;
    for (names) |name| {
        if (!std.mem.endsWith(u8, name, ".lock")) continue;
        const stem = name[0 .. name.len - 5];
        if (!reapStem(stem)) continue;
        const lock_path = std.fs.path.join(a, &.{ parent, name }) catch continue;
        const st = zc.fsx.statAt(zc.fsx.cwd, lock_path, false) catch continue;
        if (!st.isReg()) continue;

        const fd = zc.sys.openat(zc.fsx.cwd, lock_path, .{
            .ACCMODE = .RDWR,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0) catch continue;
        defer zc.sys.close(fd);

        tryLock(fd) catch continue;

        const dir_path = std.fs.path.join(a, &.{ parent, stem }) catch continue;
        eb.removeTree(a, dir_path);
        zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
        const note = std.fmt.allocPrint(a, "removed {s}: the staging directory of a run that ended without removing it", .{dir_path}) catch continue;
        notes.append(a, note) catch {};
    }
}

pub const Staging = struct {
    root: []u8,
    dir: []u8,
    lock_path: []u8,
    lock_fd: zc.sys.fd_t,

    pub const OpenResult = union(enum) {
        ok: struct { staging: Staging, notes: [][]u8 },
        err: []u8,
    };

    pub fn open(a: Allocator, root: []const u8) !OpenResult {
        const parent = try std.fs.path.join(a, &.{ root, STAGING_DIR });
        native_exec.mkdirAllNative(a, parent) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ parent, detail }) };
        };

        var notes: std.ArrayList([]u8) = .empty;
        collect(a, parent, &notes);

        const ts = eb.nowTimespec();
        const nanos: u128 = if (ts.sec < 0) 0 else @as(u128, @intCast(ts.sec)) * 1_000_000_000 + @as(u128, @intCast(ts.nsec));
        const name = try std.fmt.allocPrint(a, "{d}-{d}", .{ linux.getpid(), nanos });
        const lock_path = try std.fs.path.join(a, &.{ parent, try std.fmt.allocPrint(a, "{s}.lock", .{name}) });

        const fd = zc.sys.openat(zc.fsx.cwd, lock_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ lock_path, try eb.formatOsError(a, err) }) };
        };
        tryLock(fd) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, try eb.formatOsError(a, err) }) };
        };

        const dir_path = try std.fs.path.join(a, &.{ parent, name });
        var zbuf: [zc.sys.path_max:0]u8 = undefined;
        const zp = zc.sys.z(&zbuf, dir_path) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir_path, try eb.formatOsError(a, err) }) };
        };
        _ = zc.sys.call(linux.mkdirat, .{ zc.fsx.cwd, zp.ptr, @as(linux.mode_t, 0o700) }) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir_path, try eb.formatOsError(a, err) }) };
        };

        return .{ .ok = .{
            .staging = .{
                .root = try a.dupe(u8, root),
                .dir = dir_path,
                .lock_path = lock_path,
                .lock_fd = fd,
            },
            .notes = try notes.toOwnedSlice(a),
        } };
    }

    pub fn searchPath(self: *const Staging, a: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, self.dir);
        for (paths) |p| {
            try out.append(a, ':');
            try out.appendSlice(a, p);
        }
        return out.toOwnedSlice(a);
    }

    pub fn promote(self: *const Staging, a: Allocator) !union(enum) { ok: usize, err: []u8 } {
        const src_fd = zc.sys.openat(zc.fsx.cwd, self.dir, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ self.dir, try eb.formatOsError(a, err) }) };
        };
        defer zc.sys.close(src_fd);
        const dst_fd = zc.sys.openat(zc.fsx.cwd, self.root, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .CLOEXEC = true,
        }, 0) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ self.root, try eb.formatOsError(a, err) }) };
        };
        defer zc.sys.close(dst_fd);

        var moved: usize = 0;
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(a, self.dir);

        while (dirs.items.len > 0) {
            const d = dirs.pop().?;
            const names = eb.listDirNames(a, d) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ d, detail }) };
            };
            for (names) |name| {
                const full = try std.fs.path.join(a, &.{ d, name });
                const st = zc.fsx.statAt(zc.fsx.cwd, full, false) catch |err| {
                    return .{ .err = try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ full, try eb.formatOsError(a, err) }) };
                };
                if (st.isDir()) {
                    try dirs.append(a, full);
                    continue;
                }
                if (!st.isReg()) continue;
                if (full.len < self.dir.len) {
                    return .{ .err = try std.fmt.allocPrint(a, "refusing to promote {s}", .{full}) };
                }
                const rel = std.mem.trimStart(u8, full[self.dir.len..], "/");
                if (!relComponentsOk(rel)) {
                    return .{ .err = try std.fmt.allocPrint(a, "refusing to promote {s}", .{rel}) };
                }
                moveRel(src_fd, dst_fd, rel) catch |err| {
                    return .{ .err = try std.fmt.allocPrint(a, "cannot move {s} into {s}: {s}", .{ full, self.root, try eb.formatOsError(a, err) }) };
                };
                moved += 1;
            }
        }
        if (try self.clear(a)) |err_msg| return .{ .err = err_msg };
        return .{ .ok = moved };
    }

    pub fn clear(self: *const Staging, a: Allocator) !?[]u8 {
        eb.removeTree(a, self.dir);
        native_exec.mkdirAllNative(a, self.dir) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return try std.fmt.allocPrint(a, "cannot empty {s}: {s}", .{ self.dir, detail });
        };
        return null;
    }

    pub fn close(self: *const Staging, a: Allocator) void {
        eb.removeTree(a, self.dir);
        zc.sys.unlinkat(zc.fsx.cwd, self.lock_path, 0) catch {};
        zc.sys.close(self.lock_fd);
    }
};

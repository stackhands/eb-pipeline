//! `--include-easyblocks-from-commit` pins, materialized by `run`.
//!
//! One blobless bare repository per source URL under `[easyblocks_pins] cache`.
//! The pinned commit and its first parent are fetched, and each `.py` file the
//! commit adds or changes under `easybuild/easyblocks/` is written read-only
//! under `files/<commit>/`. The build line then uses `--include-easyblocks=`.
//! Port of `src/easyblocks_pins.rs`. git is exec'd directly; no shell.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const fsx = zc.fsx;
const sys = zc.sys;

/// The option a line pins its easyblocks with.
pub const PIN_OPTION = "--include-easyblocks-from-commit";
const prefix = "easybuild/easyblocks/";

const GitResult = union(enum) { ok: zc.proc.Result, err: []u8 };

pub const Store = struct {
    gpa: Allocator,
    git: []const u8,
    url: []const u8,
    root: []u8,
    timeout_seconds: u64,

    pub fn init(gpa: Allocator, conf: *const schema.EasyblocksPins) Allocator.Error!Store {
        const hex = eb.sha256Hex(conf.url);
        const repos = try std.fs.path.join(gpa, &.{ conf.cache, "repositories" });
        defer gpa.free(repos);
        return .{
            .gpa = gpa,
            .git = conf.git,
            .url = conf.url,
            .root = try std.fs.path.join(gpa, &.{ repos, &hex }),
            .timeout_seconds = conf.timeout_seconds,
        };
    }

    pub fn deinit(self: *Store) void {
        self.gpa.free(self.root);
        self.root = &.{};
    }

    fn gitDir(self: *const Store) Allocator.Error![]u8 {
        return std.fs.path.join(self.gpa, &.{ self.root, "objects.git" });
    }

    fn gitCmd(self: *const Store, args: []const []const u8, check: bool, envp: zc.proc.Envp) Allocator.Error!GitResult {
        const gdir = try self.gitDir();
        defer self.gpa.free(gdir);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.append(self.gpa, self.git);
        try argv.append(self.gpa, "--no-replace-objects");
        try argv.append(self.gpa, "-c");
        try argv.append(self.gpa, "protocol.ext.allow=never");
        try argv.append(self.gpa, "--git-dir");
        try argv.append(self.gpa, gdir);
        try argv.appendSlice(self.gpa, args);
        const shown = try joinShown(self.gpa, args);
        defer self.gpa.free(shown);
        return runGit(self.gpa, self.git, argv.items, shown, check, self.timeout_seconds, envp);
    }
};

pub const RewriteResult = union(enum) {
    ok: ?list_mod.ListLine,
    err: []u8,
};

pub const ApplyResult = union(enum) {
    ok: struct { lines: []list_mod.ListLine, changed: bool },
    err: []u8,
};

fn trimAscii(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and isAsciiWs(s[a])) a += 1;
    while (b > a and isAsciiWs(s[b - 1])) b -= 1;
    return s[a..b];
}

fn isAsciiWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn allocLower(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    const o = try gpa.alloc(u8, s.len);
    for (s, 0..) |c, i| o[i] = std.ascii.toLower(c);
    return o;
}

fn fullSha(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |b| if (!std.ascii.isHex(b)) return false;
    return true;
}

fn joinShown(gpa: Allocator, args: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "git");
    for (args) |a| {
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, a);
    }
    return out.toOwnedSlice(gpa);
}

fn lossyTrim(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return gpa.dupe(u8, list_mod.trimUnicode(bytes));
    return gpa.dupe(u8, trimAscii(bytes));
}

fn timeoutMs(seconds: u64) u32 {
    const ms = std.math.mul(u64, seconds, 1000) catch return std.math.maxInt(u32);
    return std.math.cast(u32, ms) orelse std.math.maxInt(u32);
}

fn termOk(term: zc.proc.Term) bool {
    return switch (term) {
        .exited => |c| c == 0,
        .signaled => false,
    };
}

const Resolved = struct { path: []const u8, owned: ?[]u8 };

fn gitEnv(gpa: Allocator, base: zc.proc.Envp) (Allocator.Error || error{InvalidArgument})!zc.env.Builder {
    var b = try zc.env.Builder.fromEnv(gpa, zc.env.Env.fromEnvp(base));
    errdefer b.deinit();
    try b.set("GIT_CONFIG_NOSYSTEM", "1");
    try b.set("GIT_CONFIG_GLOBAL", "/dev/null");
    try b.set("GIT_TERMINAL_PROMPT", "0");
    try b.set("LC_ALL", "C");
    try b.set("GIT_NO_REPLACE_OBJECTS", "1");
    const drop = [_][]const u8{
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_EXEC_PATH",
        "GIT_SSH",
        "GIT_SSH_COMMAND",
        "GIT_TEMPLATE_DIR",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_SYSTEM",
        "GIT_NAMESPACE",
        "GIT_REPLACE_REF_BASE",
        "GIT_PROXY_COMMAND",
    };
    for (drop) |n| b.unset(n);
    return b;
}

fn runGit(
    gpa: Allocator,
    git: []const u8,
    argv: []const []const u8,
    shown: []const u8,
    check: bool,
    timeout_seconds: ?u64,
    envp: zc.proc.Envp,
) Allocator.Error!GitResult {
    if (git.len == 0 or git[0] != '/') {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: git path must be absolute", .{git}) };
    }
    var env_b = gitEnv(gpa, envp) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ git, @errorName(e) }) },
    };
    defer env_b.deinit();
    const child_env = env_b.envp() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ git, @errorName(e) }) },
    };
    const ran = zc.proc.run(gpa, git, argv, child_env, .{
        .stdin = null,
        .stdout_limit = 1 << 30,
        .stderr_limit = 8 << 20,
        .timeout_ms = if (timeout_seconds) |s| timeoutMs(s) else null,
        .grace_ms = 0,
        .new_session = true,
        .exec_error = true,
    }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.TimedOut) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} took more than {d}s", .{ shown, timeout_seconds orelse 0 }) };
        }
        const detail = if (sys.asError(e)) |se| try eb.formatOsError(gpa, se) else try gpa.dupe(u8, @errorName(e));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ git, detail }) };
    };
    if (check and !termOk(ran.term)) {
        const err_txt = try lossyTrim(gpa, ran.stderr);
        defer gpa.free(err_txt);
        const msg = try std.fmt.allocPrint(gpa, "{s} failed: {s}", .{ shown, err_txt });
        ran.deinit(gpa);
        return .{ .err = msg };
    }
    return .{ .ok = ran };
}

fn dirTrusted(st: fsx.Stat) bool {
    if (!st.isDir()) return false;
    if (st.uid == linux.geteuid()) return (st.perm() & 0o002) == 0;
    if (st.uid != 0) return false;
    if ((st.perm() & linux.S.ISVTX) != 0) return true;
    return (st.perm() & 0o022) == 0;
}

fn lstatChild(dirfd: sys.fd_t, name: []const u8) sys.Error!fsx.Stat {
    return fsx.statAt(dirfd, name, false);
}

fn realDirs(gpa: Allocator, path: []const u8) (Allocator.Error)!union(enum) { ok: void, err: []u8 } {
    if (path.len == 0 or path[0] != '/') {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not a real directory", .{path}) };
    }
    const root = sys.openat(fsx.cwd, "/", .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0) catch |e| {
        const raw = try eb.formatOsError(gpa, e);
        defer gpa.free(raw);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read /: {s}", .{raw}) };
    };
    var dirfd = root;
    defer sys.close(dirfd);
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |comp| {
        try cur.append(gpa, '/');
        try cur.appendSlice(gpa, comp);
        var zbuf: [sys.path_max:0]u8 = undefined;
        const zp = sys.z(&zbuf, comp) catch |ze| {
            const raw = try eb.formatOsError(gpa, ze);
            defer gpa.free(raw);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot make {s}: {s}", .{ cur.items, raw }) };
        };
        if (lstatChild(dirfd, comp)) |st| {
            if (!dirTrusted(st)) {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not a real directory", .{cur.items}) };
            }
        } else |e| switch (e) {
            error.NotFound => {
                if (sys.call(linux.mkdirat, .{ dirfd, zp.ptr, @as(linux.mode_t, 0o700) })) |_| {} else |me| switch (me) {
                    error.Exists => {
                        const again = lstatChild(dirfd, comp) catch |se| {
                            const raw = try eb.formatOsError(gpa, se);
                            defer gpa.free(raw);
                            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ cur.items, raw }) };
                        };
                        if (!dirTrusted(again)) {
                            return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not a real directory", .{cur.items}) };
                        }
                    },
                    else => {
                        const raw = try eb.formatOsError(gpa, me);
                        defer gpa.free(raw);
                        return .{ .err = try std.fmt.allocPrint(gpa, "cannot make {s}: {s}", .{ cur.items, raw }) };
                    },
                }
                const made = lstatChild(dirfd, comp) catch |se| {
                    const raw = try eb.formatOsError(gpa, se);
                    defer gpa.free(raw);
                    return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ cur.items, raw }) };
                };
                if (!dirTrusted(made)) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not a real directory", .{cur.items}) };
                }
            },
            else => {
                const raw = try eb.formatOsError(gpa, e);
                defer gpa.free(raw);
                return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ cur.items, raw }) };
            },
        }
        const next = sys.openat(dirfd, comp, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
        }, 0) catch |oe| {
            const raw = try eb.formatOsError(gpa, oe);
            defer gpa.free(raw);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ cur.items, raw }) };
        };
        sys.close(dirfd);
        dirfd = next;
    }
    return .{ .ok = {} };
}

fn initialise(self: *const Store, envp: zc.proc.Envp) (Allocator.Error)!?[]u8 {
    const gdir = try self.gitDir();
    defer self.gpa.free(gdir);
    var missing = false;
    if (lstatChild(fsx.cwd, gdir)) |st| {
        if (!dirTrusted(st)) return try std.fmt.allocPrint(self.gpa, "{s} is not a real bare repository", .{gdir});
    } else |e| switch (e) {
        error.NotFound => missing = true,
        else => {
            const raw = try eb.formatOsError(self.gpa, e);
            defer self.gpa.free(raw);
            return try std.fmt.allocPrint(self.gpa, "cannot read {s}: {s}", .{ gdir, raw });
        },
    }
    if (missing) {
        switch (try realDirs(self.gpa, self.root)) {
            .ok => {},
            .err => |e| return e,
        }
        const argv = [_][]const u8{
            self.git,
            "--no-replace-objects",
            "-c",
            "protocol.ext.allow=never",
            "init",
            "--quiet",
            "--bare",
            gdir,
        };
        const ran = switch (try runGit(self.gpa, self.git, &argv, "git init", false, null, envp)) {
            .err => |e| return e,
            .ok => |r| r,
        };
        defer ran.deinit(self.gpa);
        if (!termOk(ran.term)) {
            const err_txt = try lossyTrim(self.gpa, ran.stderr);
            defer self.gpa.free(err_txt);
            return try std.fmt.allocPrint(self.gpa, "git init --bare {s} failed: {s}", .{ gdir, err_txt });
        }
        if (lstatChild(fsx.cwd, gdir)) |st| {
            if (!dirTrusted(st)) return try std.fmt.allocPrint(self.gpa, "{s} is not a real bare repository", .{gdir});
        } else |_| {
            return try std.fmt.allocPrint(self.gpa, "{s} is not a real bare repository", .{gdir});
        }
    }
    const bare = switch (try self.gitCmd(&.{ "rev-parse", "--is-bare-repository" }, true, envp)) {
        .err => |e| return e,
        .ok => |r| r,
    };
    defer bare.deinit(self.gpa);
    if (!std.mem.eql(u8, trimAscii(bare.stdout), "true")) {
        return try std.fmt.allocPrint(self.gpa, "{s} is not a bare repository", .{gdir});
    }
    const origin = switch (try self.gitCmd(&.{ "config", "--get", "remote.origin.url" }, false, envp)) {
        .err => |e| return e,
        .ok => |r| r,
    };
    defer origin.deinit(self.gpa);
    if (!termOk(origin.term)) {
        const add = switch (try self.gitCmd(&.{ "remote", "add", "origin", self.url }, true, envp)) {
            .err => |e| return e,
            .ok => |r| r,
        };
        add.deinit(self.gpa);
    } else if (!std.mem.eql(u8, trimAscii(origin.stdout), self.url)) {
        return try std.fmt.allocPrint(self.gpa, "{s} fetches from another URL than {s}", .{ gdir, self.url });
    }
    const keys = [_]struct { []const u8, []const u8 }{
        .{ "remote.origin.promisor", "true" },
        .{ "remote.origin.partialclonefilter", "blob:none" },
    };
    for (keys) |kv| {
        const cur = switch (try self.gitCmd(&.{ "config", "--get", kv[0] }, false, envp)) {
            .err => |e| return e,
            .ok => |r| r,
        };
        defer cur.deinit(self.gpa);
        if (!termOk(cur.term) or !std.mem.eql(u8, trimAscii(cur.stdout), kv[1])) {
            const set = switch (try self.gitCmd(&.{ "config", kv[0], kv[1] }, true, envp)) {
                .err => |e| return e,
                .ok => |r| r,
            };
            set.deinit(self.gpa);
        }
    }
    return null;
}

fn hasCommitAndParent(self: *const Store, pin: []const u8, envp: zc.proc.Envp) (Allocator.Error)!union(enum) { ok: bool, err: []u8 } {
    const commit = try std.fmt.allocPrint(self.gpa, "{s}^{{commit}}", .{pin});
    defer self.gpa.free(commit);
    const parent = try std.fmt.allocPrint(self.gpa, "{s}^1", .{pin});
    defer self.gpa.free(parent);
    const a = switch (try self.gitCmd(&.{ "rev-parse", "--verify", "-q", commit }, false, envp)) {
        .err => |e| return .{ .err = e },
        .ok => |r| r,
    };
    defer a.deinit(self.gpa);
    if (!termOk(a.term)) return .{ .ok = false };
    const b = switch (try self.gitCmd(&.{ "rev-parse", "--verify", "-q", parent }, false, envp)) {
        .err => |e| return .{ .err = e },
        .ok => |r| r,
    };
    defer b.deinit(self.gpa);
    return .{ .ok = termOk(b.term) };
}

fn freePaths(gpa: Allocator, paths: *std.ArrayList([]u8)) void {
    for (paths.items) |p| gpa.free(p);
    paths.deinit(gpa);
    paths.* = .empty;
}

fn publish(gpa: Allocator, target: []const u8, content: []const u8) (Allocator.Error)!?[]u8 {
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &want, .{});
    if (lstatChild(fsx.cwd, target)) |st| {
        if (!st.isReg() or st.isLink()) return try std.fmt.allocPrint(gpa, "{s} is not a regular file", .{target});
        const have = eb.readRegularFile(gpa, target, 1 << 30) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const raw = if (e == error.StreamTooLong) try gpa.dupe(u8, "stream too long") else try eb.formatOsError(gpa, e);
            defer gpa.free(raw);
            return try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ target, raw });
        };
        defer gpa.free(have);
        var got: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(have, &got, .{});
        if (!std.mem.eql(u8, &got, &want)) {
            return try std.fmt.allocPrint(gpa, "{s} is in the cache with other content; refusing to replace it", .{target});
        }
        return null;
    } else |e| switch (e) {
        error.NotFound => {},
        else => {
            const raw = try eb.formatOsError(gpa, e);
            defer gpa.free(raw);
            return try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ target, raw });
        },
    }
    const parent = std.fs.path.dirname(target) orelse return try gpa.dupe(u8, "a cache file has a directory");
    switch (try realDirs(gpa, parent)) {
        .ok => {},
        .err => |e| return e,
    }
    const base = std.fs.path.basename(target);
    const tmp = try std.fmt.allocPrint(gpa, "{s}/.publish-{d}-{s}", .{ parent, linux.getpid(), base });
    defer gpa.free(tmp);
    writeNew(tmp, target, content) catch |e| {
        sys.unlinkat(fsx.cwd, tmp, 0) catch {};
        const raw = try eb.formatOsError(gpa, e);
        defer gpa.free(raw);
        return try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ target, raw });
    };
    return null;
}

fn writeNew(tmp: []const u8, target: []const u8, content: []const u8) sys.Error!void {
    const fd = try sys.openat(fsx.cwd, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o444);
    var open_fd = true;
    defer if (open_fd) sys.close(fd);
    try sys.writeAll(fd, content);
    try sys.fsync(fd);
    sys.close(fd);
    open_fd = false;
    try sys.renameat(fsx.cwd, tmp, fsx.cwd, target);
    if (std.fs.path.dirname(target)) |parent| {
        const dfd = try sys.openat(fsx.cwd, parent, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
        }, 0);
        defer sys.close(dfd);
        try sys.fsync(dfd);
    }
}

fn pathUnsafe(rel: []const u8) bool {
    if (!std.mem.startsWith(u8, rel, prefix)) return true;
    if (std.mem.indexOfScalar(u8, rel, ',') != null) return true;
    var i: usize = 0;
    while (i < rel.len) {
        const len = std.unicode.utf8ByteSequenceLength(rel[i]) catch return true;
        if (i + len > rel.len) return true;
        const cp = std.unicode.utf8Decode(rel[i .. i + len]) catch return true;
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or list_mod.isUnicodeWhitespace(cp)) return true;
        i += len;
    }
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return true;
    }
    return false;
}

fn rustDebug(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.print(gpa, "\\u{{{x}}}", .{s[i]});
            i += 1;
            continue;
        };
        const end = @min(i + len, s.len);
        const cp = std.unicode.utf8Decode(s[i..end]) catch {
            try out.print(gpa, "\\u{{{x}}}", .{s[i]});
            i += 1;
            continue;
        };
        switch (cp) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0 => try out.appendSlice(gpa, "\\0"),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try out.append(gpa, @intCast(cp)),
            else => {
                if (list_mod.isUnicodeWhitespace(cp) or cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) {
                    try out.print(gpa, "\\u{{{x}}}", .{cp});
                } else try out.appendSlice(gpa, s[i..end]);
            },
        }
        i = end;
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

/// The `.py` files `pin` adds or changes under `easybuild/easyblocks/`.
pub fn materialize(self: *const Store, pin_in: []const u8, envp: zc.proc.Envp) (Allocator.Error)!union(enum) { ok: [][]u8, err: []u8 } {
    const pin = try allocLower(self.gpa, pin_in);
    defer self.gpa.free(pin);
    if (try initialise(self, envp)) |e| return .{ .err = e };
    switch (try hasCommitAndParent(self, pin, envp)) {
        .err => |e| return .{ .err = e },
        .ok => |yes| if (!yes) {
            const fetch = switch (try self.gitCmd(&.{
                "fetch",
                "--quiet",
                "--no-tags",
                "--depth=2",
                "--filter=blob:none",
                "origin",
                pin,
            }, true, envp)) {
                .err => |e| return .{ .err = e },
                .ok => |r| r,
            };
            fetch.deinit(self.gpa);
            switch (try hasCommitAndParent(self, pin, envp)) {
                .err => |e| return .{ .err = e },
                .ok => |now| if (!now) {
                    return .{ .err = try std.fmt.allocPrint(self.gpa, "{s} or its first parent is not in {s} after a fetch", .{ pin, self.url }) };
                },
            }
        },
    }
    const parent_spec = try std.fmt.allocPrint(self.gpa, "{s}^1", .{pin});
    defer self.gpa.free(parent_spec);
    const parent_out = switch (try self.gitCmd(&.{ "rev-parse", "--verify", parent_spec }, true, envp)) {
        .err => |e| return .{ .err = e },
        .ok => |r| r,
    };
    const parent = try self.gpa.dupe(u8, trimAscii(parent_out.stdout));
    parent_out.deinit(self.gpa);
    defer self.gpa.free(parent);

    const diff = switch (try self.gitCmd(&.{
        "diff-tree",
        "--no-commit-id",
        "--no-renames",
        "--name-status",
        "-r",
        "-z",
        parent,
        pin,
        "--",
        prefix,
    }, true, envp)) {
        .err => |e| return .{ .err = e },
        .ok => |r| r,
    };
    defer diff.deinit(self.gpa);

    var files: std.ArrayList([]u8) = .empty;
    errdefer freePaths(self.gpa, &files);
    var i: usize = 0;
    while (i < diff.stdout.len) {
        const a = std.mem.indexOfScalarPos(u8, diff.stdout, i, 0) orelse diff.stdout.len;
        const status = diff.stdout[i..a];
        if (a == diff.stdout.len) break;
        const b0 = a + 1;
        const b = std.mem.indexOfScalarPos(u8, diff.stdout, b0, 0) orelse diff.stdout.len;
        const raw = diff.stdout[b0..b];
        i = if (b == diff.stdout.len) diff.stdout.len else b + 1;
        if (status.len == 0 or raw.len == 0) continue;
        if (!std.mem.eql(u8, status, "A") and !std.mem.eql(u8, status, "M")) continue;
        if (!std.unicode.utf8ValidateSlice(raw)) {
            freePaths(self.gpa, &files);
            return .{ .err = try std.fmt.allocPrint(self.gpa, "{s}: an easyblock path is not UTF-8", .{pin}) };
        }
        if (!std.mem.endsWith(u8, raw, ".py")) continue;
        if (pathUnsafe(raw)) {
            const shown = try rustDebug(self.gpa, raw);
            defer self.gpa.free(shown);
            freePaths(self.gpa, &files);
            return .{ .err = try std.fmt.allocPrint(self.gpa, "{s}: unsafe easyblock path {s}", .{ pin, shown }) };
        }
        const entry = switch (try self.gitCmd(&.{ "ls-tree", "-z", pin, "--", raw }, true, envp)) {
            .err => |e| {
                freePaths(self.gpa, &files);
                return .{ .err = e };
            },
            .ok => |r| r,
        };
        defer entry.deinit(self.gpa);
        const tab = std.mem.indexOfScalar(u8, entry.stdout, '\t') orelse entry.stdout.len;
        const meta = entry.stdout[0..tab];
        var toks: [3][]const u8 = undefined;
        var ntok: usize = 0;
        var tit = std.mem.tokenizeAny(u8, meta, " \t\r\n");
        while (tit.next()) |t| {
            if (ntok < toks.len) {
                toks[ntok] = t;
                ntok += 1;
            }
        }
        if (ntok != 3) {
            freePaths(self.gpa, &files);
            return .{ .err = try std.fmt.allocPrint(self.gpa, "{s}: {s} is not in the commit", .{ pin, raw }) };
        }
        if (!std.mem.eql(u8, toks[1], "blob") or !(std.mem.eql(u8, toks[0], "100644") or std.mem.eql(u8, toks[0], "100755"))) {
            freePaths(self.gpa, &files);
            return .{ .err = try std.fmt.allocPrint(self.gpa, "{s}: {s} is not a regular file", .{ pin, raw }) };
        }
        const spec = try std.fmt.allocPrint(self.gpa, "{s}:{s}", .{ pin, raw });
        defer self.gpa.free(spec);
        const blob = switch (try self.gitCmd(&.{ "cat-file", "blob", spec }, true, envp)) {
            .err => |e| {
                freePaths(self.gpa, &files);
                return .{ .err = e };
            },
            .ok => |r| r,
        };
        defer blob.deinit(self.gpa);
        const files_root = try std.fs.path.join(self.gpa, &.{ self.root, "files", pin });
        defer self.gpa.free(files_root);
        const target = try std.fs.path.join(self.gpa, &.{ files_root, raw });
        if (try publish(self.gpa, target, blob.stdout)) |e| {
            self.gpa.free(target);
            freePaths(self.gpa, &files);
            return .{ .err = e };
        }
        try files.append(self.gpa, target);
    }
    if (files.items.len == 0) {
        freePaths(self.gpa, &files);
        return .{ .err = try std.fmt.allocPrint(self.gpa, "{s} adds or changes no .py file under {s}", .{ pin, prefix }) };
    }
    return .{ .ok = try files.toOwnedSlice(self.gpa) };
}

const Pin = struct {
    at: usize,
    width: usize,
    value: []const u8,
};

const PinsResult = union(enum) { ok: []Pin, err: []u8 };

fn refusePin(gpa: Allocator, out: *std.ArrayList(Pin), msg: []u8) PinsResult {
    out.deinit(gpa);
    return .{ .err = msg };
}

fn pinsOf(gpa: Allocator, args: []const []u8) Allocator.Error!PinsResult {
    var out: std.ArrayList(Pin) = .empty;
    errdefer out.deinit(gpa);
    const eq = PIN_OPTION ++ "=";
    var i: usize = 0;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, eq)) {
            const value = a[eq.len..];
            if (!fullSha(value)) {
                return refusePin(gpa, &out, try std.fmt.allocPrint(gpa, "{s} needs a full 40-digit commit, not {s}", .{ PIN_OPTION, value }));
            }
            try out.append(gpa, .{ .at = i, .width = 1, .value = value });
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, PIN_OPTION)) {
            if (i + 1 >= args.len) {
                return refusePin(gpa, &out, try std.fmt.allocPrint(gpa, "{s} has no commit", .{PIN_OPTION}));
            }
            const value = args[i + 1];
            if (!fullSha(value)) {
                return refusePin(gpa, &out, try std.fmt.allocPrint(gpa, "{s} needs a full 40-digit commit, not {s}", .{ PIN_OPTION, value }));
            }
            try out.append(gpa, .{ .at = i, .width = 2, .value = value });
            i += 2;
            continue;
        }
        i += 1;
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn freeArgs(gpa: Allocator, args: *std.ArrayList([]u8)) void {
    for (args.items) |a| gpa.free(a);
    args.deinit(gpa);
    args.* = .empty;
}

fn pinOwns(pins: []const Pin, idx: usize) bool {
    for (pins) |p| {
        if (idx >= p.at and idx < p.at + p.width) return true;
    }
    return false;
}

/// `line` with each easyblocks pin replaced by the files `provider` gives.
/// `provider.files` appends path slices and returns an owned error string, or null.
pub fn rewrite(gpa: Allocator, line: *const list_mod.ListLine, provider: anytype) !RewriteResult {
    const pins = switch (try pinsOf(gpa, line.args)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(pins);
    if (pins.len == 0) return .{ .ok = null };

    var args: std.ArrayList([]u8) = .empty;
    errdefer freeArgs(gpa, &args);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    var first: ?usize = null;
    var saw: usize = 0;
    var i: usize = 0;
    while (i < line.args.len) {
        const a = line.args[i];
        var pin_here: ?Pin = null;
        for (pins) |p| if (p.at == i) {
            pin_here = p;
            break;
        };
        if (pin_here) |p| {
            saw += 1;
            if (first == null) first = args.items.len;
            if (try provider.files(p.value, &paths)) |e| {
                freeArgs(gpa, &args);
                return .{ .err = e };
            }
            i += p.width;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--include-easyblocks=")) {
            if (first == null) first = args.items.len;
            var it = std.mem.splitScalar(u8, a["--include-easyblocks=".len..], ',');
            while (it.next()) |part| try paths.append(gpa, part);
        } else if (std.mem.eql(u8, a, "--include-easyblocks")) {
            if (first == null) first = args.items.len;
            if (i + 1 >= line.args.len) {
                freeArgs(gpa, &args);
                return .{ .err = try gpa.dupe(u8, "--include-easyblocks has no paths") };
            }
            if (!pinOwns(pins, i + 1)) {
                var it = std.mem.splitScalar(u8, line.args[i + 1], ',');
                while (it.next()) |part| try paths.append(gpa, part);
                i += 1;
            }
        } else {
            try args.append(gpa, try gpa.dupe(u8, a));
        }
        i += 1;
    }
    if (saw != pins.len) {
        freeArgs(gpa, &args);
        return .{ .err = try gpa.dupe(u8, "easyblocks pin was not rewritten") };
    }
    const at = first orelse {
        freeArgs(gpa, &args);
        return .{ .err = try gpa.dupe(u8, "easyblocks pin was not rewritten") };
    };
    var flag: std.ArrayList(u8) = .empty;
    errdefer flag.deinit(gpa);
    try flag.appendSlice(gpa, "--include-easyblocks=");
    for (paths.items, 0..) |p, n| {
        if (n > 0) try flag.append(gpa, ',');
        try flag.appendSlice(gpa, p);
    }
    try args.insert(gpa, at, try flag.toOwnedSlice(gpa));

    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(gpa);
    try raw.appendSlice(gpa, line.easyconfig);
    for (args.items) |arg| {
        try raw.append(gpa, ' ');
        try raw.appendSlice(gpa, arg);
    }
    const easy = try gpa.dupe(u8, line.easyconfig);
    errdefer gpa.free(easy);
    return .{ .ok = .{
        .raw = try raw.toOwnedSlice(gpa),
        .easyconfig = easy,
        .args = try args.toOwnedSlice(gpa),
    } };
}

fn lineHasPin(line: *const list_mod.ListLine) bool {
    for (line.args) |a| if (std.mem.startsWith(u8, a, PIN_OPTION)) return true;
    return false;
}

fn releaseLines(gpa: Allocator, lines: []list_mod.ListLine) void {
    for (lines) |*l| l.deinit(gpa);
    gpa.free(lines);
}

/// `lines` with every easyblocks pin materialized under `conf`'s cache.
/// Takes ownership of `lines`. On error the input lines are freed.
pub fn apply(gpa: Allocator, conf: *const schema.EasyblocksPins, lines: []list_mod.ListLine, envp: zc.proc.Envp) (Allocator.Error)!ApplyResult {
    var any = false;
    for (lines) |*l| if (lineHasPin(l)) {
        any = true;
        break;
    };
    if (!any) return .{ .ok = .{ .lines = lines, .changed = false } };

    var store = try Store.init(gpa, conf);
    defer store.deinit();
    switch (try realDirs(gpa, store.root)) {
        .ok => {},
        .err => |e| {
            releaseLines(gpa, lines);
            return .{ .err = e };
        },
    }
    const lock_path = try std.fs.path.join(gpa, &.{ store.root, "lock" });
    defer gpa.free(lock_path);
    const fd = sys.openat(fsx.cwd, lock_path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
    }, 0o600) catch |e| {
        const raw = try eb.formatOsError(gpa, e);
        defer gpa.free(raw);
        releaseLines(gpa, lines);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot open {s}: {s}", .{ lock_path, raw }) };
    };
    defer sys.close(fd);
    while (true) {
        const rc = linux.flock(fd, @as(i32, std.posix.LOCK.EX));
        const e = linux.errno(rc);
        if (e == .SUCCESS) break;
        if (e == .INTR) continue;
        const raw = try eb.formatErrno(gpa, e);
        defer gpa.free(raw);
        releaseLines(gpa, lines);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot lock {s}: {s}", .{ lock_path, raw }) };
    }

    const Cache = struct {
        gpa: Allocator,
        store: *const Store,
        envp: zc.proc.Envp,
        done: std.StringHashMapUnmanaged([][]u8) = .empty,

        fn deinit(self: *@This()) void {
            var it = self.done.iterator();
            while (it.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                for (e.value_ptr.*) |p| self.gpa.free(p);
                self.gpa.free(e.value_ptr.*);
            }
            self.done.deinit(self.gpa);
        }

        fn files(self: *@This(), pin: []const u8, out: *std.ArrayList([]const u8)) (Allocator.Error)!?[]u8 {
            const key = try allocLower(self.gpa, pin);
            if (self.done.get(key)) |have| {
                self.gpa.free(key);
                for (have) |p| try out.append(self.gpa, p);
                return null;
            }
            switch (try materialize(self.store, key, self.envp)) {
                .err => |e| {
                    self.gpa.free(key);
                    return e;
                },
                .ok => |paths| {
                    self.done.put(self.gpa, key, paths) catch |e| {
                        self.gpa.free(key);
                        for (paths) |p| self.gpa.free(p);
                        self.gpa.free(paths);
                        return e;
                    };
                    for (paths) |p| try out.append(self.gpa, p);
                    return null;
                },
            }
        }
    };
    var cache = Cache{ .gpa = gpa, .store = &store, .envp = envp };
    defer cache.deinit();

    var out: std.ArrayList(list_mod.ListLine) = .empty;
    errdefer {
        for (out.items) |*l| l.deinit(gpa);
        out.deinit(gpa);
    }
    errdefer releaseLines(gpa, lines);
    var changed = false;
    var i: usize = 0;
    while (i < lines.len) : (i += 1) {
        var line = lines[i];
        switch (try rewrite(gpa, &line, &cache)) {
            .err => |e| {
                releaseLines(gpa, lines);
                for (out.items) |*l| l.deinit(gpa);
                out.deinit(gpa);
                return .{ .err = e };
            },
            .ok => |maybe| {
                if (maybe) |n| {
                    changed = true;
                    out.append(gpa, n) catch |err| {
                        var doomed = n;
                        doomed.deinit(gpa);
                        return err;
                    };
                    line.deinit(gpa);
                    lines[i] = .{ .raw = &.{}, .easyconfig = &.{}, .args = &.{} };
                } else {
                    try out.append(gpa, line);
                    lines[i] = .{ .raw = &.{}, .easyconfig = &.{}, .args = &.{} };
                }
            },
        }
    }
    const owned = try out.toOwnedSlice(gpa);
    releaseLines(gpa, lines);
    return .{ .ok = .{ .lines = owned, .changed = changed } };
}

fn oneLine(gpa: Allocator, text: []const u8) !list_mod.ListLine {
    const parsed = switch (try list_mod.parseList(gpa, text)) {
        .ok => |ls| ls,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    if (parsed.len != 1) {
        list_mod.freeLines(gpa, parsed);
        return error.TestUnexpectedResult;
    }
    const line = parsed[0];
    gpa.free(parsed);
    return line;
}

test "a pin becomes the files in one include easyblocks" {
    const gpa = std.testing.allocator;
    const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const text = try std.fmt.allocPrint(gpa, "X-1.eb --include-easyblocks=/k/a.py --include-systems=s {s}={s} --include-easyblocks /k/b.py\n", .{ PIN_OPTION, sha });
    defer gpa.free(text);
    var line = try oneLine(gpa, text);
    defer line.deinit(gpa);
    const Stub = struct {
        gpa: Allocator,
        sha: []const u8,
        fn files(self: *@This(), pin: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!?[]u8 {
            if (!std.mem.eql(u8, pin, self.sha)) return try std.fmt.allocPrint(self.gpa, "unexpected pin {s}", .{pin});
            try out.append(self.gpa, "/c/x.py");
            try out.append(self.gpa, "/c/y.py");
            return null;
        }
    };
    var stub = Stub{ .gpa = gpa, .sha = sha };
    var n = switch (try rewrite(gpa, &line, &stub)) {
        .ok => |m| m orelse return error.TestUnexpectedResult,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer n.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), n.args.len);
    try std.testing.expectEqualStrings("--include-easyblocks=/k/a.py,/c/x.py,/c/y.py,/k/b.py", n.args[0]);
    try std.testing.expectEqualStrings("--include-systems=s", n.args[1]);
    try std.testing.expectEqualStrings("X-1.eb --include-easyblocks=/k/a.py,/c/x.py,/c/y.py,/k/b.py --include-systems=s", n.raw);

    var plain = try oneLine(gpa, "Y-1.eb -f\n");
    defer plain.deinit(gpa);
    switch (try rewrite(gpa, &plain, &stub)) {
        .ok => |m| try std.testing.expect(m == null),
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    }
}

test "a short pin is refused" {
    const gpa = std.testing.allocator;
    const text = try std.fmt.allocPrint(gpa, "X-1.eb {s}=abc\n", .{PIN_OPTION});
    defer gpa.free(text);
    var line = try oneLine(gpa, text);
    defer line.deinit(gpa);
    const Stub = struct {
        fn files(_: *@This(), _: []const u8, _: *std.ArrayList([]const u8)) error{Called}!?[]u8 {
            return error.Called;
        }
    };
    var stub = Stub{};
    switch (try rewrite(gpa, &line, &stub)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "full 40-digit commit") != null);
        },
    }
}

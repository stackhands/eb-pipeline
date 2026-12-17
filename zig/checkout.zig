//! `exec update-checkout`: move a site checkout onto its remote branch, then
//! give its files the permissions the stack expects.
//!
//! The checkout moves with `git fetch origin` and `git reset --keep
//! @{upstream}`. A git failure stops the command before any permission
//! change. The permission walk holds a descriptor for each directory and
//! never follows a link. A path it cannot change is reported and left as it
//! was; that path does not stop the update.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const staged = @import("staged_prepare.zig");

const Allocator = std.mem.Allocator;
const sys = zc.sys;
const fsx = zc.fsx;

/// Which permission pass follows the update.
pub const Modes = enum {
    /// One-letter directories readable by all, the rest closed to group and others.
    easyconfigs,
    /// Each top-level entry readable by group and others, without descending.
    easyblocks,
};

/// `chmod go-rwx`, keeping set-id and sticky bits.
pub fn closed(mode: u32) u32 {
    return mode & ~@as(u32, 0o077);
}

/// `chmod go-rwx,go+rX`: read for group and others, and search or execute
/// where the owner has it or the path is a directory.
pub fn readable(mode: u32, dir: bool) u32 {
    const x: u32 = if (dir or mode & 0o100 != 0) 0o011 else 0;
    return closed(mode) | 0o044 | x;
}

/// `chmod go+r`.
pub fn shared(mode: u32) u32 {
    return mode | 0o044;
}

const Tally = struct {
    changed: usize = 0,
    failed: usize = 0,
};

fn chmodHeld(fd: sys.fd_t, mode: u32) sys.Error!void {
    var buf: [64]u8 = undefined;
    const path = staged.procFd(&buf, fd);
    _ = try sys.call(linux.chmod, .{ path.ptr, @as(linux.mode_t, mode) });
}

fn errText(gpa: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (err == error.Replaced) return gpa.dupe(u8, "replaced while it was being walked");
    if (err == error.OutOfMemory) return gpa.dupe(u8, "out of memory");
    if (sys.asError(err)) |se| return eb.formatOsError(gpa, se);
    return gpa.dupe(u8, @errorName(err));
}

const Adjust = *const fn (u32, bool) u32;

fn useClosed(mode: u32, dir: bool) u32 {
    _ = dir;
    return closed(mode);
}

fn useReadable(mode: u32, dir: bool) u32 {
    return readable(mode, dir);
}

fn useShared(mode: u32, dir: bool) u32 {
    _ = dir;
    return shared(mode);
}

fn listNames(gpa: Allocator, fd: sys.fd_t) (sys.Error || Allocator.Error)![][]u8 {
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (try it.next()) |ent| try names.append(gpa, try gpa.dupe(u8, ent.name));
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names.toOwnedSlice(gpa);
}

fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn walk(
    gpa: Allocator,
    dir: sys.fd_t,
    name: []const u8,
    shown: []const u8,
    new: Adjust,
    deep: bool,
    t: *Tally,
) void {
    walkOne(gpa, dir, name, shown, new, deep, t) catch |err| {
        const text = errText(gpa, err) catch return;
        defer gpa.free(text);
        zc.cli.print(2, "update-checkout: {s}: {s}; left as it was\n", .{ shown, text });
        t.failed += 1;
    };
}

fn walkOne(
    gpa: Allocator,
    dir: sys.fd_t,
    name: []const u8,
    shown: []const u8,
    new: Adjust,
    deep: bool,
    t: *Tally,
) (sys.Error || Allocator.Error || error{Replaced})!void {
    const held = try staged.openAt(dir, name, .{ .PATH = true });
    defer sys.close(held);
    const st = try staged.fstat(held);
    if (staged.kind(st) == fsx.S.IFLNK) return;
    const is_dir = staged.kind(st) == fsx.S.IFDIR;
    const mode = st.perm();
    const want = new(mode, is_dir);
    if (want != mode) {
        try chmodHeld(held, want);
        t.changed += 1;
    }
    if (!deep or !is_dir) return;

    const d = try staged.openAt(dir, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
    defer sys.close(d);
    const again = try staged.fstat(d);
    if (again.dev != st.dev or again.ino != st.ino) return error.Replaced;
    const names = try listNames(gpa, d);
    defer freeNames(gpa, names);
    for (names) |n| {
        const child = try std.fs.path.join(gpa, &.{ shown, n });
        defer gpa.free(child);
        walk(gpa, d, n, child, new, deep, t);
    }
}

fn oneLetter(name: []const u8) bool {
    return name.len == 1 and std.ascii.isLower(name[0]);
}

fn pass(gpa: Allocator, repo: []const u8, modes: Modes) (sys.Error || Allocator.Error)!struct { usize, usize } {
    const fd = try sys.openat(fsx.cwd, repo, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(fd);
    const names = try listNames(gpa, fd);
    defer freeNames(gpa, names);
    var t = Tally{};
    for (names) |n| {
        if (n.len > 0 and n[0] == '.') continue;
        const shown = try std.fs.path.join(gpa, &.{ repo, n });
        defer gpa.free(shown);
        switch (modes) {
            .easyconfigs => if (oneLetter(n))
                walk(gpa, fd, n, shown, useReadable, true, &t)
            else
                walk(gpa, fd, n, shown, useClosed, true, &t),
            .easyblocks => walk(gpa, fd, n, shown, useShared, false, &t),
        }
    }
    return .{ t.changed, t.failed };
}

fn joinArgs(gpa: Allocator, args: []const []const u8) Allocator.Error![]u8 {
    var n: usize = 0;
    for (args, 0..) |a, i| {
        if (i > 0) n += 1;
        n += a.len;
    }
    const out = try gpa.alloc(u8, n);
    var i: usize = 0;
    for (args, 0..) |a, k| {
        if (k > 0) {
            out[i] = ' ';
            i += 1;
        }
        @memcpy(out[i..][0..a.len], a);
        i += a.len;
    }
    return out;
}

const GitResult = union(enum) { ok, err: []u8 };

fn git(gpa: Allocator, git_bin: []const u8, repo: []const u8, args: []const []const u8) Allocator.Error!GitResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, git_bin);
    try argv.append(gpa, "-C");
    try argv.append(gpa, repo);
    for (args) |a| try argv.append(gpa, a);
    const envp: zc.proc.Envp = @ptrCast(std.c.environ);
    const res = zc.proc.run(gpa, git_bin, argv.items, envp, .{
        .stdin = null,
        .stdout_fd = 1,
        .stderr_fd = 2,
        .timeout_ms = null,
        .exec_error = true,
        .new_session = true,
    }) catch |err| {
        const detail = if (sys.asError(err)) |se|
            try eb.formatOsError(gpa, se)
        else
            try gpa.dupe(u8, @errorName(err));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ git_bin, detail }) };
    };
    defer res.deinit(gpa);
    const status = switch (res.term) {
        .exited => |c| if (c == 0) return .ok else try std.fmt.allocPrint(gpa, "exit status: {d}", .{c}),
        .signaled => |s| try std.fmt.allocPrint(gpa, "signal: {d}", .{s}),
    };
    defer gpa.free(status);
    const joined = try joinArgs(gpa, args);
    defer gpa.free(joined);
    return .{ .err = try std.fmt.allocPrint(gpa, "git {s}: {s}", .{ joined, status }) };
}

fn mainInner(gpa: Allocator, git_bin: []const u8, repo: []const u8, branch: ?[]const u8, modes: Modes) Allocator.Error!i32 {
    for ([_][]const u8{ git_bin, repo }) |p| {
        if (!std.fs.path.isAbsolute(p)) {
            zc.cli.print(2, "update-checkout: {s}: not an absolute path\n", .{p});
            return 2;
        }
    }
    if (branch) |b| if (b.len == 0 or b[0] == '-') {
        zc.cli.print(2, "update-checkout: a branch name cannot be empty or start with `-`\n", .{});
        return 2;
    };
    zc.cli.out("update-checkout: {s}\n", .{repo});

    var checkout_argv = [_][]const u8{ "checkout", "", "--" };
    const fetch_argv = [_][]const u8{ "fetch", "origin" };
    const reset_argv = [_][]const u8{ "reset", "--keep", "@{upstream}" };
    const log_argv = [_][]const u8{ "--no-pager", "log", "--oneline", "-1" };
    var steps: [4][]const []const u8 = undefined;
    var n: usize = 0;
    if (branch) |b| {
        checkout_argv[1] = b;
        steps[n] = &checkout_argv;
        n += 1;
    }
    steps[n] = &fetch_argv;
    n += 1;
    steps[n] = &reset_argv;
    n += 1;
    steps[n] = &log_argv;
    n += 1;
    for (steps[0..n]) |s| {
        switch (try git(gpa, git_bin, repo, s)) {
            .ok => {},
            .err => |e| {
                defer gpa.free(e);
                zc.cli.print(2, "update-checkout: {s}: {s}\n", .{ repo, e });
                return 1;
            },
        }
    }
    const tallied = pass(gpa, repo, modes) catch |err| {
        const detail = if (sys.asError(err)) |se|
            try eb.formatOsError(gpa, se)
        else
            try gpa.dupe(u8, @errorName(err));
        defer gpa.free(detail);
        zc.cli.print(2, "update-checkout: cannot list {s}: {s}\n", .{ repo, detail });
        return 1;
    };
    zc.cli.out("update-checkout: {s}: {d} modes changed, {d} paths left as they were\n", .{ repo, tallied[0], tallied[1] });
    return 0;
}

/// `exec update-checkout`. Status 0 when the checkout is at its remote
/// branch (whatever paths the permission pass had to leave), 1 when git
/// failed or `repo` cannot be listed, 2 when a path is not absolute or the
/// branch reads as an option.
pub fn main(gpa: Allocator, git_bin: []const u8, repo: []const u8, branch: ?[]const u8, modes: Modes) i32 {
    return mainInner(gpa, git_bin, repo, branch, modes) catch |err| {
        zc.cli.print(2, "update-checkout: {s}\n", .{@errorName(err)});
        return 1;
    };
}

test "modes match symbolic chmod and keep the special bits" {
    try std.testing.expectEqual(@as(u32, 0o2700), closed(0o2775));
    try std.testing.expectEqual(@as(u32, 0o600), closed(0o644));
    try std.testing.expectEqual(@as(u32, 0o2755), readable(0o2770, true));
    try std.testing.expectEqual(@as(u32, 0o644), readable(0o600, false));
    try std.testing.expectEqual(@as(u32, 0o755), readable(0o710, false));
    try std.testing.expectEqual(@as(u32, 0o644), readable(0o617, false));
    try std.testing.expectEqual(@as(u32, 0o644), shared(0o600));
    try std.testing.expectEqual(@as(u32, 0o1744), shared(0o1700));
}

test "only a single lowercase letter names a recipe directory" {
    try std.testing.expect(oneLetter("a"));
    try std.testing.expect(!oneLetter("A"));
    try std.testing.expect(!oneLetter("ab"));
    try std.testing.expect(!oneLetter("1"));
    try std.testing.expect(!oneLetter(""));
}

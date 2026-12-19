//! `exec staged-prepare`: close staged trees and prepared module files to
//! others, descriptor-relative, without following a symbolic link.
//!
//! A directory descriptor is held at each level. Every name is opened with
//! `O_NOFOLLOW` against the directory it was listed in. A name that is a
//! link, or that becomes a link after it was listed, is left alone: neither
//! its target's group nor its target's mode changes.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const Allocator = std.mem.Allocator;
const sys = zc.sys;
const fsx = zc.fsx;

const keep_uid: linux.uid_t = std.math.maxInt(linux.uid_t);

/// `openat` of `name` in `dir` with `O_NOFOLLOW|O_CLOEXEC` added to `flags`.
/// The caller closes the descriptor.
pub fn openAt(dir: sys.fd_t, name: []const u8, flags: linux.O) sys.Error!sys.fd_t {
    var f = flags;
    f.NOFOLLOW = true;
    f.CLOEXEC = true;
    return sys.openat(dir, name, f, 0);
}

/// `fstat` of an open descriptor, including an `O_PATH` descriptor.
pub fn fstat(fd: sys.fd_t) sys.Error!fsx.Stat {
    return fsx.fstat(fd);
}

/// File-type bits of `st` (`S_IFMT`).
pub fn kind(st: fsx.Stat) u32 {
    return st.mode & fsx.S.IFMT;
}

/// `/proc/self/fd/<fd>`, the kernel's name for the inode `fd` already holds.
pub fn procFd(buf: *[64]u8, fd: sys.fd_t) [:0]const u8 {
    return std.mem.printSentinel(buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
}

fn chmodHeld(fd: sys.fd_t, mode: u32) sys.Error!void {
    var buf: [64]u8 = undefined;
    const path = procFd(&buf, fd);
    _ = try sys.call(linux.chmod, .{ path.ptr, @as(linux.mode_t, mode) });
}

fn chownHeld(fd: sys.fd_t, gid: u32) sys.Error!void {
    var buf: [64]u8 = undefined;
    const path = procFd(&buf, fd);
    _ = try sys.call(linux.chown, .{ path.ptr, keep_uid, gid });
}

fn listNames(gpa: Allocator, fd: sys.fd_t) (sys.Error || Allocator.Error)![][]u8 {
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (try it.next()) |ent| {
        try names.append(gpa, try gpa.dupe(u8, ent.name));
    }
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

/// Give `name` in `dir` the group and take every permission from others,
/// then do the same below it when it is a directory. A link is left alone.
/// `fail` receives the replacement message when the directory inode changes.
fn closeAt(
    gpa: Allocator,
    dir: sys.fd_t,
    name: []const u8,
    gid: u32,
    count: *usize,
    fail: *?[]u8,
    fail_link: bool,
) (sys.Error || Allocator.Error || error{Replaced})!void {
    const held = try openAt(dir, name, .{ .PATH = true });
    defer sys.close(held);
    const st = try fstat(held);
    if (kind(st) == fsx.S.IFLNK) {
        if (fail_link) {
            fail.* = try std.fmt.allocPrint(gpa, "{s} is a symbolic link", .{name});
            return error.Replaced;
        }
        return;
    }
    // A chown can clear the set-id bits, so the mode read before it is the
    // one written back, onto the inode this descriptor holds.
    try chownHeld(held, gid);
    try chmodHeld(held, st.perm() & ~@as(u32, 0o007));
    count.* += 1;
    if (kind(st) != fsx.S.IFDIR) return;

    const d = try openAt(dir, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
    defer sys.close(d);
    const again = try fstat(d);
    if (again.dev != st.dev or again.ino != st.ino) {
        fail.* = try std.fmt.allocPrint(gpa, "{s} was replaced while it was being closed", .{name});
        return error.Replaced;
    }
    const names = try listNames(gpa, d);
    defer freeNames(gpa, names);
    for (names) |n| try closeAt(gpa, d, n, gid, count, fail, false);
}

const PathResult = union(enum) { ok, err: []u8 };

fn osText(gpa: Allocator, err: sys.Error) Allocator.Error![]u8 {
    return eb.formatOsError(gpa, err);
}

fn openWalk(path: []const u8) sys.Error!sys.fd_t {
    var dir = try sys.openat(fsx.cwd, "/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    errdefer sys.close(dir);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.NotDir;
        const next = try openAt(dir, comp, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
        sys.close(dir);
        dir = next;
    }
    return dir;
}

fn closePath(gpa: Allocator, path: []const u8, gid: u32, count: *usize) Allocator.Error!PathResult {
    if (std.mem.findScalar(u8, path, 0) != null) {
        return .{ .err = try gpa.dupe(u8, "data provided contains a nul byte") };
    }
    if (!std.fs.path.isAbsolute(path)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not absolute", .{path}) };
    }
    const name = std.fs.path.basename(path);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} names no entry", .{path}) };
    }
    const parent: []const u8 = std.fs.path.dirname(path) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} names no entry", .{path}) };
    };
    const dir = openWalk(parent) catch |err| {
        if (err == error.NotFound) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} does not exist", .{path}) };
        }
        return .{ .err = try osText(gpa, err) };
    };
    defer sys.close(dir);
    var fail: ?[]u8 = null;
    closeAt(gpa, dir, name, gid, count, &fail, true) catch |err| {
        if (err == error.NotFound) {
            if (fail) |m| gpa.free(m);
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} does not exist", .{path}) };
        }
        if (fail) |m| return .{ .err = m };
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Replaced) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} was replaced while it was being closed", .{name}) };
        }
        if (sys.asError(err)) |se| return .{ .err = try osText(gpa, se) };
        return .{ .err = try gpa.dupe(u8, @errorName(err)) };
    };
    return .ok;
}

/// `path` with its links resolved, as far as the path exists.
fn real(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    if (eb.realpathAlloc(gpa, path)) |p| {
        return p;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    const name = std.fs.path.basename(path);
    if (name.len == 0) return gpa.dupe(u8, path);
    const parent = std.fs.path.dirname(path) orelse return gpa.dupe(u8, path);
    if (std.mem.eql(u8, parent, path)) return gpa.dupe(u8, path);
    const rp = try real(gpa, parent);
    defer gpa.free(rp);
    return std.fs.path.join(gpa, &.{ rp, name });
}

fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    if (std.fs.path.isAbsolute(path) != std.fs.path.isAbsolute(prefix)) return false;
    var pit = std.mem.splitScalar(u8, path, '/');
    var qit = std.mem.splitScalar(u8, prefix, '/');
    while (qit.next()) |comp| {
        if (comp.len == 0) continue;
        const got = while (pit.next()) |c| {
            if (c.len != 0) break c;
        } else return false;
        if (!std.mem.eql(u8, got, comp)) return false;
    }
    return true;
}

fn jsonString(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const child = v.object.get(key) orelse return null;
    if (child != .string or child.string.len == 0) return null;
    return child.string;
}

fn freeStrs(gpa: Allocator, items: [][]u8) void {
    for (items) |s| gpa.free(s);
    gpa.free(items);
}

/// Module paths of `context` outside the trees it names. A staged tree
/// belongs under `stage_software`, a prepared module file under
/// `state_root`. A root the context does not name is not checked.
/// The caller frees every string and the slice.
pub fn strays(gpa: Allocator, context: std.json.Value) Allocator.Error![][]u8 {
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |s| gpa.free(s);
        found.deinit(gpa);
    }
    const modules = if (context == .object) context.object.get("modules") else null;
    const items: []const std.json.Value = if (modules) |m| if (m == .array) m.array.items else &.{} else &.{};
    const keys = [_][2][]const u8{ .{ "staged", "stage_software" }, .{ "prepared", "state_root" } };
    for (keys) |pair| {
        const root_s = jsonString(context, pair[1]) orelse continue;
        const root = try real(gpa, root_s);
        defer gpa.free(root);
        for (items) |m| {
            const p = jsonString(m, pair[0]) orelse continue;
            const rp = try real(gpa, p);
            defer gpa.free(rp);
            if (!pathStartsWith(rp, root)) try found.append(gpa, try gpa.dupe(u8, p));
        }
    }
    return found.toOwnedSlice(gpa);
}

/// Close every staged tree and prepared module file of `context` to others,
/// in group `gid`. `.err` is the io error text; the caller frees it.
pub fn apply(gpa: Allocator, context: std.json.Value, gid: u32) Allocator.Error!union(enum) { ok: usize, err: []u8 } {
    var count: usize = 0;
    const modules = if (context == .object) context.object.get("modules") else null;
    const items: []const std.json.Value = if (modules) |m| if (m == .array) m.array.items else &.{} else &.{};
    const keys = [_][]const u8{ "staged", "prepared" };
    for (items) |m| {
        for (keys) |key| {
            const p = jsonString(m, key) orelse continue;
            if (!std.fs.path.isAbsolute(p)) {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} path {s} is not absolute", .{ key, p }) };
            }
            switch (try closePath(gpa, p, gid, &count)) {
                .ok => {},
                .err => |e| return .{ .err = e },
            }
        }
    }
    return .{ .ok = count };
}

fn jsonDetail(err: anyerror) []const u8 {
    if (err == error.UnexpectedEndOfInput) return "EOF while parsing a value";
    if (err == error.InvalidCharacter) return "expected value";
    if (err == error.UnexpectedToken) return "expected value";
    return @errorName(err);
}

const ContextLoad = union(enum) {
    ok: struct {
        bytes: []u8,
        parsed: std.json.Parsed(std.json.Value),
    },
    err: []u8,
};

fn readContext(gpa: Allocator, path: []const u8) Allocator.Error!ContextLoad {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch |err| {
        const detail = try osText(gpa, err);
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot open {s}: {s}", .{ path, detail }) };
    };
    defer sys.close(fd);
    const st = fstat(fd) catch |err| {
        const detail = try osText(gpa, err);
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot inspect {s}: {s}", .{ path, detail }) };
    };
    if (st.uid != linux.geteuid()) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} belongs to another account", .{path}) };
    }
    const bytes = fsx.readAll(gpa, fd, 64 * 1024 * 1024) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const detail = if (sys.asError(err)) |se| try osText(gpa, se) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not JSON: {s}", .{ path, detail }) };
    };
    errdefer gpa.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not JSON: invalid UTF-8", .{path}) };
    }
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not JSON: {s}", .{ path, jsonDetail(err) }) };
    };
    return .{ .ok = .{ .bytes = bytes, .parsed = parsed } };
}

fn joinComma(gpa: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var n: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) n += 2;
        n += p.len;
    }
    const out = try gpa.alloc(u8, n);
    var i: usize = 0;
    for (parts, 0..) |p, k| {
        if (k > 0) {
            out[i] = ',';
            out[i + 1] = ' ';
            i += 2;
        }
        @memcpy(out[i..][0..p.len], p);
        i += p.len;
    }
    return out;
}

fn mainInner(gpa: Allocator, gid: ?u32, context_path: []const u8) Allocator.Error!i32 {
    if (gid == null) {
        zc.cli.out("staged-prepare: no licence group; staged tree left as built\n", .{});
        return 0;
    }
    const loaded = try readContext(gpa, context_path);
    const ctx = switch (loaded) {
        .err => |e| {
            defer gpa.free(e);
            zc.cli.print(2, "staged-prepare: {s}\n", .{e});
            return 1;
        },
        .ok => |c| c,
    };
    defer {
        ctx.parsed.deinit();
        gpa.free(ctx.bytes);
    }
    const outside = try strays(gpa, ctx.parsed.value);
    defer freeStrs(gpa, outside);
    if (outside.len != 0) {
        const list = try joinComma(gpa, outside);
        defer gpa.free(list);
        zc.cli.print(2, "staged-prepare: outside the run's trees: {s}\n", .{list});
        return 1;
    }
    switch (try apply(gpa, ctx.parsed.value, gid.?)) {
        .ok => |n| {
            zc.cli.out("staged-prepare: group {d}, no access for others, on {d} paths\n", .{ gid.?, n });
            return 0;
        },
        .err => |e| {
            defer gpa.free(e);
            zc.cli.print(2, "staged-prepare: {s}\n", .{e});
            return 1;
        },
    }
}

/// `exec staged-prepare [--gid GID] CONTEXT`: 0 when done, 1 when refused.
pub fn main(gpa: Allocator, gid: ?u32, context_path: []const u8) i32 {
    return mainInner(gpa, gid, context_path) catch |err| {
        zc.cli.print(2, "staged-prepare: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn writeFile(path: []const u8, body: []const u8, mode: u32) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, mode);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
    try sys.fchmod(fd, mode);
}

fn mkdir(path: []const u8, mode: u32) !void {
    var buf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&buf, path);
    _ = sys.call(linux.mkdirat, .{ linux.AT.FDCWD, z.ptr, @as(linux.mode_t, 0o755) }) catch |err| switch (err) {
        error.Exists => 0,
        else => return err,
    };
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try sys.fchmod(fd, mode);
}

test "strays flags a module outside the named root" {
    const gpa = std.testing.allocator;
    const text =
        \\{"stage_software":"/tmp","state_root":"/tmp","modules":[{"staged":"/etc","prepared":"/tmp/x"}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const found = try strays(gpa, parsed.value);
    defer freeStrs(gpa, found);
    var saw_etc = false;
    var saw_tmp = false;
    for (found) |p| {
        if (std.mem.eql(u8, p, "/etc")) saw_etc = true;
        if (std.mem.eql(u8, p, "/tmp/x")) saw_tmp = true;
    }
    try std.testing.expect(saw_etc);
    try std.testing.expect(!saw_tmp);
}

test "a relative staged path is refused" {
    const gpa = std.testing.allocator;
    const text =
        \\{"modules":[{"staged":"rel"}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const got = try apply(gpa, parsed.value, 0);
    switch (got) {
        .ok => return error.Unexpected,
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("staged path rel is not absolute", e);
        },
    }
}

test "apply closes a staged tree and leaves a link target alone" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-stage-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};

    const stage = try std.fs.path.join(gpa, &.{ root, "stage" });
    defer gpa.free(stage);
    const tree = try std.fs.path.join(gpa, &.{ stage, "Foo" });
    defer gpa.free(tree);
    const bin = try std.fs.path.join(gpa, &.{ tree, "bin" });
    defer gpa.free(bin);
    const prog = try std.fs.path.join(gpa, &.{ bin, "foo" });
    defer gpa.free(prog);
    const outside = try std.fs.path.join(gpa, &.{ root, "outside" });
    defer gpa.free(outside);
    const link = try std.fs.path.join(gpa, &.{ tree, "link" });
    defer gpa.free(link);
    const state = try std.fs.path.join(gpa, &.{ root, "state" });
    defer gpa.free(state);
    const prepared = try std.fs.path.join(gpa, &.{ state, "mod.lua" });
    defer gpa.free(prepared);
    const context = try std.fs.path.join(gpa, &.{ state, "prepare-context.json" });
    defer gpa.free(context);

    try mkdir(stage, 0o755);
    try mkdir(tree, 0o2755);
    try mkdir(bin, 0o755);
    try writeFile(prog, "x", 0o755);
    try writeFile(outside, "x", 0o644);
    {
        var zb: [sys.path_max:0]u8 = undefined;
        var nb: [sys.path_max:0]u8 = undefined;
        const zt = try sys.z(&zb, outside);
        const zn = try sys.z(&nb, link);
        _ = try sys.call(linux.symlinkat, .{ zt.ptr, linux.AT.FDCWD, zn.ptr });
    }
    try mkdir(state, 0o755);
    try writeFile(prepared, "x", 0o644);
    const body = try std.fmt.allocPrint(gpa,
        \\{{"stage_software":"{s}","state_root":"{s}","modules":[{{"staged":"{s}","prepared":"{s}"}}]}}
    , .{ stage, state, tree, prepared });
    defer gpa.free(body);
    try writeFile(context, body, 0o644);

    const loaded = try readContext(gpa, context);
    const ctx = switch (loaded) {
        .ok => |c| c,
        .err => |e| {
            defer gpa.free(e);
            return error.Unexpected;
        },
    };
    defer {
        ctx.parsed.deinit();
        gpa.free(ctx.bytes);
    }
    const stray_paths = try strays(gpa, ctx.parsed.value);
    defer freeStrs(gpa, stray_paths);
    try std.testing.expectEqual(@as(usize, 0), stray_paths.len);
    const applied = try apply(gpa, ctx.parsed.value, linux.getegid());
    switch (applied) {
        .ok => |n| try std.testing.expectEqual(@as(usize, 4), n),
        .err => |e| {
            defer gpa.free(e);
            return error.Unexpected;
        },
    }

    const tree_st = try fsx.statAt(fsx.cwd, tree, false);
    const bin_st = try fsx.statAt(fsx.cwd, bin, false);
    const prog_st = try fsx.statAt(fsx.cwd, prog, false);
    const prep_st = try fsx.statAt(fsx.cwd, prepared, false);
    const out_st = try fsx.statAt(fsx.cwd, outside, false);
    const link_st = try fsx.statAt(fsx.cwd, link, false);
    try std.testing.expectEqual(@as(u32, 0o2750), tree_st.perm());
    try std.testing.expectEqual(@as(u32, 0o750), bin_st.perm());
    try std.testing.expectEqual(@as(u32, 0o750), prog_st.perm());
    try std.testing.expectEqual(@as(u32, 0o640), prep_st.perm());
    try std.testing.expectEqual(@as(u32, 0o644), out_st.perm());
    try std.testing.expect(link_st.isLink());
    try std.testing.expectEqual(linux.getegid(), tree_st.gid);
    try std.testing.expectEqual(linux.getegid(), prog_st.gid);
    try std.testing.expectEqual(linux.getegid(), prep_st.gid);
}

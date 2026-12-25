//! Opt-in resume from a prior result (parity port of `src/resume.rs`).

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;

pub const PriorLine = struct {
    easyconfig: []const u8,
    status: []const u8,
    outputs: []const []const u8,
};

pub const Prior = struct {
    digest: []const u8,
    lines: []const PriorLine,
};

pub const LoadResult = union(enum) {
    ok: Prior,
    err: struct { code: u8, msg: []u8 },
};

pub const DigestResult = union(enum) {
    ok: []u8,
    err: struct { code: u8, msg: []u8 },
};

pub fn easyconfigTrees(site: *const schema.Site) []const []const u8 {
    if (site.resume_cfg) |r| {
        if (r.enabled and r.easyconfigs.len > 0) return r.easyconfigs;
    }
    if (site.shards) |s| return s.easyconfigs;
    return &.{};
}

pub fn roots(a: Allocator, lines: []const list_mod.ListLine) Allocator.Error![][]u8 {
    var seen: std.StringHashMapUnmanaged(void) = .{};
    var out: std.ArrayList([]u8) = .empty;
    for (lines) |line| {
        const pkg = try eb.packageOf(a, line.easyconfig);
        if (pkg.name.len == 0) continue;
        const root = if (pkg.version) |v|
            try std.fmt.allocPrint(a, "{s}=={s}", .{ pkg.name, v })
        else
            try a.dupe(u8, pkg.name);
        if (!seen.contains(root)) {
            try seen.put(a, root, {});
            try out.append(a, root);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn hashesPath(a: Allocator, log_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ log_dir, "input-hashes.txt" });
}

pub fn orderPath(a: Allocator, log_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ log_dir, "input-order.txt" });
}

pub fn workspaceKey(a: Allocator, repo: []const u8) Allocator.Error![]u8 {
    if (std.mem.indexOfAny(u8, repo, "_%") == null) {
        var out: std.ArrayList(u8) = .empty;
        var all_dot_or_us = true;
        for (repo) |c| {
            const ch: u8 = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') c else '_';
            if (ch != '_' and ch != '.') all_dot_or_us = false;
            try out.append(a, ch);
        }
        if (out.items.len == 0 or all_dot_or_us) {
            return a.dupe(u8, "repository");
        }
        return out.toOwnedSlice(a);
    }

    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (repo) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '.') {
            try out.append(a, b);
        } else {
            try out.appendSlice(a, &[_]u8{ '%', hex[b >> 4], hex[b & 0x0f] });
        }
    }
    return out.toOwnedSlice(a);
}

pub fn load(a: Allocator, path: []const u8) !LoadResult {
    const text = eb.readTextFile(a, path, 64 * 1024 * 1024) catch |err| {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try readFailure(a, path, err, true),
        } };
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        const detail: []const u8 = if (e == error.UnexpectedEndOfInput) "EOF while parsing a value" else @errorName(e);
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, detail }),
        } };
    };
    if (parsed != .object) {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "{s} is not an eb-pipeline result", .{path}),
        } };
    }
    const obj = parsed.object;
    const kind_ok = if (obj.get("kind")) |k| (k == .string and std.mem.eql(u8, k.string, "result")) else false;
    if (!kind_ok) {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "{s} is not an eb-pipeline result", .{path}),
        } };
    }

    const digest = blk: {
        if (obj.get("input_digest")) |d| {
            if (d == .string and d.string.len > 0) break :blk d.string;
        }
        return .{ .err = .{
            .code = eb.Exit.refused,
            .msg = try std.fmt.allocPrint(a, "{s} has no input_digest; the prior run did not record one", .{path}),
        } };
    };

    const raw_lines = blk: {
        if (obj.get("lines")) |l| {
            if (l == .array) break :blk l.array.items;
        }
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "{s} has no lines array", .{path}),
        } };
    };

    var out: std.ArrayList(PriorLine) = .empty;
    for (raw_lines, 0..) |item, i| {
        if (item != .object) {
            return .{ .err = .{
                .code = eb.Exit.usage,
                .msg = try std.fmt.allocPrint(a, "{s}: lines[{d}].easyconfig must be a string", .{ path, i }),
            } };
        }
        const ec = blk: {
            if (item.object.get("easyconfig")) |v| {
                if (v == .string) break :blk v.string;
            }
            return .{ .err = .{
                .code = eb.Exit.usage,
                .msg = try std.fmt.allocPrint(a, "{s}: lines[{d}].easyconfig must be a string", .{ path, i }),
            } };
        };
        const status = if (item.object.get("status")) |v| (if (v == .string) v.string else "") else "";
        var outputs: std.ArrayList([]const u8) = .empty;
        if (item.object.get("outputs")) |ov| {
            if (ov == .array) {
                for (ov.array.items) |o| {
                    if (o == .string) try outputs.append(a, o.string);
                }
            }
        }
        try out.append(a, .{
            .easyconfig = ec,
            .status = status,
            .outputs = try outputs.toOwnedSlice(a),
        });
    }

    return .{ .ok = .{
        .digest = digest,
        .lines = try out.toOwnedSlice(a),
    } };
}

/// Read the digest named by `log_path` and `hashes_path`.
/// The log must contain one `incomplete=0` count.
/// The hash file must be non-empty.
/// The returned digest is lowercase hex, and both files are released before return.
pub fn digestFromLog(a: Allocator, log_path: []const u8, hashes_path: []const u8) !DigestResult {
    const text = eb.readTextFile(a, log_path, 64 * 1024 * 1024) catch |err| {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try readFailure(a, log_path, err, true),
        } };
    };
    defer a.free(text);

    const incomplete = switch (try incompleteOf(a, text)) {
        .ok => |n| n,
        .err => |e| return .{ .err = .{ .code = eb.Exit.failed, .msg = e } },
    };
    if (incomplete != 0) {
        return .{ .err = .{
            .code = eb.Exit.refused,
            .msg = try std.fmt.allocPrint(a, "eb-stack stack order input identity is incomplete ({d} modules); see {s}", .{ incomplete, log_path }),
        } };
    }

    const bytes = eb.readRegularFile(a, hashes_path, 64 * 1024 * 1024) catch |err| {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try readFailure(a, hashes_path, err, false),
        } };
    };
    defer a.free(bytes);
    if (bytes.len == 0) {
        return .{ .err = .{
            .code = eb.Exit.refused,
            .msg = try std.fmt.allocPrint(a, "eb-stack stack order wrote an empty hash file {s}", .{hashes_path}),
        } };
    }

    const dig = eb.sha256Hex(bytes);
    return .{ .ok = try a.dupe(u8, &dig) };
}

/// Copy `err` into `cannot read <path>: ...` and release a formatted errno.
/// `not_regular` selects the digest-log wording for `error.NotRegularFile`.
fn readFailure(a: Allocator, path: []const u8, err: anyerror, not_regular: bool) ![]u8 {
    const owned = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else null;
    defer if (owned) |detail| a.free(detail);
    const detail: []const u8 = owned orelse if (not_regular and err == error.NotRegularFile) "not a regular file" else @errorName(err);
    return std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail });
}

fn incompleteOf(a: Allocator, log_text: []const u8) !union(enum) { ok: usize, err: []u8 } {
    var found: ?usize = null;
    var lines_it = std.mem.splitScalar(u8, log_text, '\n');
    while (lines_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "hashes=")) continue;
        const rest = trimmed[7..];
        var tok_it = std.mem.tokenizeAny(u8, rest, " \t");
        var raw_opt: ?[]const u8 = null;
        while (tok_it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "incomplete=")) {
                raw_opt = tok[11..];
                break;
            }
        }
        const raw = raw_opt orelse continue;
        const n = std.fmt.parseInt(usize, raw, 10) catch {
            return .{ .err = try std.fmt.allocPrint(a, "eb-stack stack order printed an invalid incomplete count `{s}`", .{raw}) };
        };
        if (found != null) {
            return .{ .err = try a.dupe(u8, "eb-stack stack order printed more than one `incomplete=` count") };
        }
        found = n;
    }
    if (found) |n| return .{ .ok = n };
    return .{ .err = try a.dupe(u8, "eb-stack stack order printed no `incomplete=` count") };
}

pub fn outputsFor(prior: *const Prior, easyconfig: []const u8) []const []const u8 {
    for (prior.lines) |l| {
        if (std.mem.eql(u8, l.easyconfig, easyconfig) and std.mem.eql(u8, l.status, "success")) {
            return l.outputs;
        }
    }
    return &.{};
}

pub const UnitSlice = struct {
    name: []const u8,
    lines: []const list_mod.ListLine,
};

fn isPrefix(name: []const u8) bool {
    return std.mem.eql(u8, name, "all") or
        std.mem.eql(u8, name, "cpu-prerequisites") or
        std.mem.eql(u8, name, "prelude");
}

fn outputPathOk(p: []const u8) bool {
    if (p.len < 2 or p[0] != '/' or std.mem.indexOfScalar(u8, p, 0) != null) return false;
    const banned = [_][]const u8{
        "/bin/",  "/sbin/", "/usr/", "/lib/", "/lib64/",
        "/etc/",  "/proc/", "/dev/", "/sys/", "/run/",
        "/boot/",
    };
    for (banned) |b| if (std.mem.startsWith(u8, p, b)) return false;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    var parts: usize = 0;
    var saw_modules = false;
    var module_tree = false;
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
        if (std.mem.eql(u8, c, "modules")) saw_modules = true else if (saw_modules and std.mem.eql(u8, c, "all")) module_tree = true;
        parts += 1;
    }
    // A resume output is a module file the pipeline recorded under
    // `<modules_root>/all`. Scratch prefixes such as /tmp hold those trees
    // in tests and on nodes; a path that is not that tree is not an output.
    return parts >= 4 and module_tree;
}

fn outputsExist(paths: []const []const u8) bool {
    if (paths.len == 0) return false;
    for (paths) |p| {
        if (!outputPathOk(p)) return false;
        const st = zc.fsx.statAt(zc.fsx.cwd, p, false) catch return false;
        if (!st.isReg()) return false;
    }
    return true;
}

pub fn unitsToSkip(a: Allocator, units: []const UnitSlice, prior: *const Prior) Allocator.Error!std.StringHashMapUnmanaged(void) {
    const used = try a.alloc(bool, prior.lines.len);
    @memset(used, false);
    var blocked = false;
    var skip: std.StringHashMapUnmanaged(void) = .{};

    for (units) |u| {
        var claimed: ?[]usize = null;
        if (!blocked and u.lines.len > 0) {
            claimed = try claim(a, u.lines, prior, used);
        }
        if (claimed) |idxs| {
            for (idxs) |idx| used[idx] = true;
            try skip.put(a, u.name, {});
        } else if (isPrefix(u.name)) {
            blocked = true;
        }
    }
    return skip;
}

fn claim(a: Allocator, lines: []const list_mod.ListLine, prior: *const Prior, used: []const bool) Allocator.Error!?[]usize {
    const local = try a.dupe(bool, used);
    var idxs: std.ArrayList(usize) = .empty;
    for (lines) |line| {
        var found: ?usize = null;
        for (prior.lines, 0..) |p, i| {
            if (!local[i] and
                std.mem.eql(u8, p.easyconfig, line.easyconfig) and
                std.mem.eql(u8, p.status, "success") and
                outputsExist(p.outputs))
            {
                found = i;
                break;
            }
        }
        const idx = found orelse return null;
        local[idx] = true;
        try idxs.append(a, idx);
    }
    return try idxs.toOwnedSlice(a);
}

pub fn previewWord(skipped: bool) []const u8 {
    return if (skipped) "skip" else "rebuild";
}

test "previewWord names a skipped unit and a rebuilt unit" {
    try std.testing.expectEqualStrings("skip", previewWord(true));
    try std.testing.expectEqualStrings("rebuild", previewWord(false));
}

test "workspaceKey encodes safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("repository", try workspaceKey(a, "/"));
    try std.testing.expectEqualStrings("_opt_eb", try workspaceKey(a, "/opt/eb"));
    try std.testing.expectEqualStrings("%2Fopt%2Fa%5Fb", try workspaceKey(a, "/opt/a_b"));
}

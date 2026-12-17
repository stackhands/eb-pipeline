//! Sibling tools: binaries, version probing, help inspection, and exit-code mapping.
const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;

pub const Tool = enum {
    eb_stack,
    eb_keep_logs,
    eb_staged_rebuild,
    eb_local,
    eb_where,

    pub const all = [_]Tool{
        .eb_stack,
        .eb_keep_logs,
        .eb_staged_rebuild,
        .eb_local,
        .eb_where,
    };

    pub fn key(self: Tool) []const u8 {
        return @tagName(self);
    }

    pub fn defaultBin(self: Tool) []const u8 {
        return switch (self) {
            .eb_stack => "eb-stack",
            .eb_keep_logs => "eb-keep-logs",
            .eb_staged_rebuild => "eb-staged-rebuild",
            .eb_local => "eb-local",
            .eb_where => "eb-where",
        };
    }

    pub fn spec(self: Tool, s: *const schema.Site) ?*const schema.ToolSpec {
        const t = &(s.site.tools orelse return null);
        return switch (self) {
            .eb_stack => if (t.eb_stack) |*x| x else null,
            .eb_keep_logs => if (t.eb_keep_logs) |*x| x else null,
            .eb_staged_rebuild => if (t.eb_staged_rebuild) |*x| x else null,
            .eb_local => if (t.eb_local) |*x| x else null,
            .eb_where => if (t.eb_where) |*x| x else null,
        };
    }

    pub fn bin(self: Tool, s: *const schema.Site) []const u8 {
        if (self.spec(s)) |sp| {
            if (sp.bin) |b| return b;
        }
        return self.defaultBin();
    }

    /// True when the user explicitly overrode `[site.tools.<tool>] bin` in the
    /// site file. When false for `eb_where`, `eb-pipeline` calls
    /// `zig_common.inventory` directly in-process instead of spawning a subprocess.
    pub fn hasExplicitBin(self: Tool, s: *const schema.Site) bool {
        if (self.spec(s)) |sp| {
            return sp.bin != null;
        }
        return false;
    }

    pub fn minVersion(self: Tool, s: *const schema.Site) ?[]const u8 {
        if (self.spec(s)) |sp| return sp.min_version;
        return null;
    }
};

pub fn needed(gpa: Allocator, s: *const schema.Site) Allocator.Error![]Tool {
    var out: std.ArrayList(Tool) = .empty;
    errdefer out.deinit(gpa);

    const needs_stack = s.shardsOn() != null or
        s.resumeOn() != null or
        s.admissionOn() != null or
        s.sbomOn() != null or
        s.attestOn() != null or
        (if (s.closureOn()) |c| c.ledger_log != null else false);
    if (needs_stack) try out.append(gpa, .eb_stack);
    if (s.logsOn() != null) try out.append(gpa, .eb_keep_logs);
    if (s.rebuildOn() != null) try out.append(gpa, .eb_staged_rebuild);
    if (s.closureOn() != null) try out.append(gpa, .eb_local);
    if (s.inventoryOn() != null) try out.append(gpa, .eb_where);
    return out.toOwnedSlice(gpa);
}

pub fn parseVersion(gpa: Allocator, raw: []const u8) Allocator.Error!?[]u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const s = std.mem.trimStart(u8, trimmed, "v");
    if (s.len == 0) return null;

    var parts: std.ArrayList(u64) = .empty;
    errdefer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| {
        if (p.len == 0) {
            parts.deinit(gpa);
            return null;
        }
        const n = std.fmt.parseInt(u64, p, 10) catch {
            parts.deinit(gpa);
            return null;
        };
        try parts.append(gpa, n);
    }
    return try parts.toOwnedSlice(gpa);
}

pub fn cmpVersion(a: []const u64, b: []const u64) std.math.Order {
    const n = @max(a.len, b.len);
    for (0..n) |i| {
        const x: u64 = if (i < a.len) a[i] else 0;
        const y: u64 = if (i < b.len) b[i] else 0;
        if (x != y) return std.math.order(x, y);
    }
    return .eq;
}

pub fn findVersion(gpa: Allocator, output: []const u8) Allocator.Error!?[]u64 {
    var it = std.mem.tokenizeAny(u8, output, " \t\r\n,()");
    while (it.next()) |tok| {
        const t = std.mem.trimStart(u8, tok, "v");
        if (t.len == 0 or !std.ascii.isDigit(t[0])) continue;
        var end: usize = 0;
        while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) : (end += 1) {}
        const core = std.mem.trimEnd(u8, t[0..end], ".");
        if (try parseVersion(gpa, core)) |v| return v;
    }
    return null;
}

pub fn joinVersion(gpa: Allocator, v: []const u64) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (v, 0..) |n, idx| {
        if (idx > 0) try out.append(gpa, '.');
        try out.print(gpa, "{d}", .{n});
    }
    return out.toOwnedSlice(gpa);
}

pub const ProbeResult = union(enum) {
    ok: []u64,
    err: []u8,
};

pub fn probe(gpa: Allocator, bin: []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) Allocator.Error!ProbeResult {
    const resolved = (try zc.proc.resolveExecutable(gpa, bin, env_map.get("PATH"))) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run `{s} --version`: No such file or directory (os error 2)", .{bin}) };
    };
    defer gpa.free(resolved);

    const argv = [_][]const u8{ bin, "--version" };
    const r = zc.proc.run(gpa, resolved, &argv, envp, .{
        .stdout_limit = 64 * 1024,
        .stderr_limit = 64 * 1024,
        .exec_error = true,
    }) catch |err| {
        const detail = if (zc.sys.asError(err)) |se|
            try eb.formatOsError(gpa, se)
        else
            try gpa.dupe(u8, @errorName(err));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run `{s} --version`: {s}", .{ bin, detail }) };
    };
    defer {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, r.stdout);
    try text.appendSlice(gpa, r.stderr);

    if (r.term.code() != 0) {
        const detail = std.mem.trim(u8, text.items, " \t\r\n");
        if (detail.len == 0) {
            return .{ .err = try std.fmt.allocPrint(gpa, "`{s} --version` exited {d}", .{ bin, r.term.code() }) };
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s} --version` exited {d}: {s}", .{ bin, r.term.code(), detail }) };
    }

    if (try findVersion(gpa, text.items)) |v| {
        return .{ .ok = v };
    }
    const trimmed = std.mem.trim(u8, text.items, " \t\r\n");
    return .{ .err = try std.fmt.allocPrint(gpa, "`{s} --version` printed no version: {s}", .{ bin, trimmed }) };
}

pub const HelpListsResult = union(enum) {
    ok: bool,
    err: []u8,
};

pub fn helpLists(gpa: Allocator, bin: []const u8, env_map: zc.env.Env, envp: zc.proc.Envp, option: []const u8) Allocator.Error!HelpListsResult {
    const resolved = (try zc.proc.resolveExecutable(gpa, bin, env_map.get("PATH"))) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run `{s} --help`: No such file or directory (os error 2)", .{bin}) };
    };
    defer gpa.free(resolved);

    const argv = [_][]const u8{ bin, "--help" };
    const r = zc.proc.run(gpa, resolved, &argv, envp, .{
        .stdout_limit = 256 * 1024,
        .stderr_limit = 64 * 1024,
        .exec_error = true,
    }) catch |err| {
        const detail = if (zc.sys.asError(err)) |se|
            try eb.formatOsError(gpa, se)
        else
            try gpa.dupe(u8, @errorName(err));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run `{s} --help`: {s}", .{ bin, detail }) };
    };
    defer {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    if (r.term.code() != 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s} --help` exited {d}", .{ bin, r.term.code() }) };
    }
    return .{ .ok = std.mem.indexOf(u8, r.stdout, option) != null };
}

pub fn checkOne(gpa: Allocator, s: *const schema.Site, tool: Tool, probe_without_minimum: bool, env_map: zc.env.Env, envp: zc.proc.Envp) Allocator.Error!?[]u8 {
    const min_str = tool.minVersion(s);
    if (min_str == null and !probe_without_minimum) return null;

    // Built-in zig_common.inventory replaces eb-where when bin is not overridden.
    if (tool == .eb_where and !tool.hasExplicitBin(s)) {
        const builtin_ver = [_]u64{ 0, 1, 0 };
        if (min_str) |ms| {
            if (try parseVersion(gpa, ms)) |mv| {
                defer gpa.free(mv);
                if (cmpVersion(&builtin_ver, mv) == .lt) {
                    const f_str = try joinVersion(gpa, &builtin_ver);
                    defer gpa.free(f_str);
                    const m_str = try joinVersion(gpa, mv);
                    defer gpa.free(m_str);
                    return try std.fmt.allocPrint(gpa, "{s}: version {s} is below min_version {s}", .{ tool.key(), f_str, m_str });
                }
            }
        }
        return null;
    }

    const bin = tool.bin(s);
    const pr = try probe(gpa, bin, env_map, envp);
    const found = switch (pr) {
        .ok => |v| v,
        .err => |msg| {
            defer gpa.free(msg);
            return try std.fmt.allocPrint(gpa, "{s}: {s}", .{ tool.key(), msg });
        },
    };
    defer gpa.free(found);

    if (min_str) |ms| {
        if (try parseVersion(gpa, ms)) |mv| {
            defer gpa.free(mv);
            if (cmpVersion(found, mv) == .lt) {
                const f_str = try joinVersion(gpa, found);
                defer gpa.free(f_str);
                const m_str = try joinVersion(gpa, mv);
                defer gpa.free(m_str);
                return try std.fmt.allocPrint(gpa, "{s}: version {s} is below min_version {s}", .{ tool.key(), f_str, m_str });
            }
        }
    }
    return null;
}

pub fn checkVersions(gpa: Allocator, s: *const schema.Site, probe_all: bool, env_map: zc.env.Env, envp: zc.proc.Envp) Allocator.Error!?[]u8 {
    const tools_list = try needed(gpa, s);
    defer gpa.free(tools_list);
    var problems: std.ArrayList([]u8) = .empty;
    defer {
        for (problems.items) |p| gpa.free(p);
        problems.deinit(gpa);
    }
    for (tools_list) |t| {
        if (try checkOne(gpa, s, t, probe_all, env_map, envp)) |prob| {
            try problems.append(gpa, prob);
        }
    }
    if (problems.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (problems.items, 0..) |p, idx| {
        if (idx > 0) try out.appendSlice(gpa, "; ");
        try out.appendSlice(gpa, p);
    }
    return try out.toOwnedSlice(gpa);
}

pub const StagedOutcome = enum { ok, refused, pending, failed };

pub fn mapStaged(code: i32) StagedOutcome {
    return switch (code) {
        0 => .ok,
        2 => .refused,
        75 => .pending,
        else => .failed,
    };
}

pub const RotateOutcome = enum { ok, locked, failed };

pub fn mapRotate(code: i32) RotateOutcome {
    return switch (code) {
        0 => .ok,
        75 => .locked,
        else => .failed,
    };
}

test "version parsing and comparison" {
    const gpa = std.testing.allocator;
    const a = (try parseVersion(gpa, "v1.2.3")).?;
    defer gpa.free(a);
    const b = (try parseVersion(gpa, "1.2")).?;
    defer gpa.free(b);
    try std.testing.expectEqual(std.math.Order.gt, cmpVersion(a, b));

    const found = (try findVersion(gpa, "eb-stack 0.9.4 (commit abc)")).?;
    defer gpa.free(found);
    try std.testing.expectEqualSlices(u64, &.{ 0, 9, 4 }, found);
}

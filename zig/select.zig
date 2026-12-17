//! Per-target selection of build list lines (matches `src/select.rs`).
const std = @import("std");
const schema = @import("schema.zig");
const list_mod = @import("list");

const Allocator = std.mem.Allocator;

pub const Selected = struct {
    planned: bool,
    args: [][]u8,

    pub fn deinit(self: Selected, gpa: Allocator) void {
        for (self.args) |a| gpa.free(a);
        gpa.free(self.args);
    }
};

pub const SelectResult = union(enum) {
    ok: Selected,
    err: []u8,
};

const TokensResult = union(enum) {
    ok: struct { found: bool, tokens: [][]u8 },
    err: []u8,
};

fn extractTokens(gpa: Allocator, option: []const u8, separator: []const u8, line: *const list_mod.ListLine) Allocator.Error!TokensResult {
    var found = false;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |t| gpa.free(t);
        out.deinit(gpa);
    }

    const eq = try std.fmt.allocPrint(gpa, "{s}=", .{option});
    defer gpa.free(eq);

    var i: usize = 0;
    while (i < line.args.len) : (i += 1) {
        const a = line.args[i];
        var value: ?[]const u8 = null;
        if (std.mem.eql(u8, a, option)) {
            found = true;
            i += 1;
            if (i < line.args.len and !std.mem.startsWith(u8, line.args[i], "-")) {
                value = line.args[i];
            } else {
                for (out.items) |t| gpa.free(t);
                out.deinit(gpa);
                return .{ .err = try std.fmt.allocPrint(gpa, "selector option `{s}` needs a value in `{s}`", .{ option, line.raw }) };
            }
        } else if (std.mem.startsWith(u8, a, eq)) {
            found = true;
            const v = a[eq.len..];
            if (v.len == 0) {
                for (out.items) |t| gpa.free(t);
                out.deinit(gpa);
                return .{ .err = try std.fmt.allocPrint(gpa, "selector option `{s}` needs a value in `{s}`", .{ option, line.raw }) };
            }
            value = v;
        }

        if (value) |v| {
            var count_added: usize = 0;
            var it = std.mem.splitSequence(u8, v, separator);
            while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t\r\n");
                if (trimmed.len > 0) {
                    try out.append(gpa, try gpa.dupe(u8, trimmed));
                    count_added += 1;
                }
            }
            if (count_added == 0) {
                for (out.items) |t| gpa.free(t);
                out.deinit(gpa);
                return .{ .err = try std.fmt.allocPrint(gpa, "selector option `{s}` needs a value in `{s}`", .{ option, line.raw }) };
            }
        }
    }

    return .{ .ok = .{ .found = found, .tokens = try out.toOwnedSlice(gpa) } };
}

fn stripped(gpa: Allocator, option: []const u8, args: []const []const u8) Allocator.Error![][]u8 {
    const eq = try std.fmt.allocPrint(gpa, "{s}=", .{option});
    defer gpa.free(eq);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |a| gpa.free(a);
        out.deinit(gpa);
    }

    var i: usize = 0;
    while (i < args.len) {
        if (std.mem.eql(u8, args[i], option)) {
            i += 2;
            continue;
        }
        if (!std.mem.startsWith(u8, args[i], eq)) {
            try out.append(gpa, try gpa.dupe(u8, args[i]));
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn namesTarget(sel: *const schema.Select, tokens: []const []const u8) bool {
    for (tokens) |t| {
        if (std.mem.eql(u8, t, sel.value)) return true;
        for (sel.aliases) |alias| {
            if (std.mem.eql(u8, t, alias)) return true;
        }
    }
    return false;
}

pub fn selectLine(gpa: Allocator, sel: *const schema.Select, line: *const list_mod.ListLine) Allocator.Error!SelectResult {
    const inc_res = try extractTokens(gpa, sel.option, sel.separator, line);
    const inc = switch (inc_res) {
        .ok => |v| v,
        .err => |m| return .{ .err = m },
    };
    defer {
        for (inc.tokens) |t| gpa.free(t);
        gpa.free(inc.tokens);
    }

    var planned = if (inc.found)
        namesTarget(sel, inc.tokens)
    else
        !std.mem.eql(u8, sel.when_absent, "none");

    var args: [][]u8 = if (sel.strip)
        try stripped(gpa, sel.option, line.args)
    else blk: {
        var dup = try gpa.alloc([]u8, line.args.len);
        errdefer gpa.free(dup);
        for (line.args, 0..) |a, idx| dup[idx] = try gpa.dupe(u8, a);
        break :blk dup;
    };
    errdefer {
        for (args) |a| gpa.free(a);
        gpa.free(args);
    }

    if (sel.exclude_option) |excl_opt| {
        const exc_res = try extractTokens(gpa, excl_opt, sel.separator, line);
        const exc = switch (exc_res) {
            .ok => |v| v,
            .err => |m| {
                for (args) |a| gpa.free(a);
                gpa.free(args);
                return .{ .err = m };
            },
        };
        defer {
            for (exc.tokens) |t| gpa.free(t);
            gpa.free(exc.tokens);
        }
        if (namesTarget(sel, exc.tokens)) {
            planned = false;
        }
        if (sel.strip) {
            const next = try stripped(gpa, excl_opt, args);
            for (args) |a| gpa.free(a);
            gpa.free(args);
            args = next;
        }
    }

    return .{ .ok = .{ .planned = planned, .args = args } };
}

test "selectLine handles inclusion, aliases, exclusion, and strip" {
    const gpa = std.testing.allocator;
    const aliases = [_][]const u8{"site"};
    const sel = schema.Select{
        .option = "--only-targets",
        .value = "a",
        .aliases = &aliases,
        .exclude_option = "--not-targets",
        .strip = true,
    };
    var args_slice = [_][]u8{
        @constCast("--rebuild"),
        @constCast("--only-targets"),
        @constCast("b,site"),
        @constCast("--not-targets=c"),
        @constCast("-f"),
    };
    const line = list_mod.ListLine{
        .raw = @constCast("Foo-1.0.eb --rebuild --only-targets b,site --not-targets=c -f"),
        .easyconfig = @constCast("Foo-1.0.eb"),
        .args = &args_slice,
    };
    const r = try selectLine(gpa, &sel, &line);
    switch (r) {
        .err => return error.TestUnexpectedResult,
        .ok => |s| {
            defer s.deinit(gpa);
            try std.testing.expect(s.planned);
            try std.testing.expectEqual(@as(usize, 2), s.args.len);
            try std.testing.expectEqualStrings("--rebuild", s.args[0]);
            try std.testing.expectEqualStrings("-f", s.args[1]);
        },
    }
}

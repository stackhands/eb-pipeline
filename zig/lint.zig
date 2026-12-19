//! Placeholder lint for example site files, built on `zig_common.toml`.
const std = @import("std");
const zc = @import("zig_common");

const Allocator = std.mem.Allocator;

const roots = [_][]const u8{ "/opt", "/srv", "/scratch" };
const file_exts = [_][]const u8{
    "eb",   "json", "toml", "list", "lock", "log", "txt",
    "yaml", "yml",  "cfg",  "conf", "gz",   "tar",
};

fn pathComponentsOk(p: []const u8) bool {
    if (std.mem.indexOfScalar(u8, p, 0) != null or std.mem.indexOfScalar(u8, p, '\\') != null) return false;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    }
    return true;
}

fn pathOk(p: []const u8) bool {
    if (!pathComponentsOk(p) or p.len == 0 or p[0] != '/') return false;
    for (roots) |r| {
        if (std.mem.eql(u8, p, r)) return true;
        if (p.len > r.len and std.mem.startsWith(u8, p, r) and p[r.len] == '/') return true;
    }
    return false;
}

fn hostOk(h: []const u8) bool {
    return std.mem.eql(u8, h, "example.org") or
        std.mem.endsWith(u8, h, ".example.org") or
        std.mem.eql(u8, h, "invalid") or
        std.mem.endsWith(u8, h, ".invalid");
}

fn looksLikeHost(t: []const u8) bool {
    if (t.len == 0 or std.mem.indexOfScalar(u8, t, '/') != null) return false;
    var last_dot: ?usize = null;
    for (t, 0..) |c, i| {
        if (c >= 0x80) return false;
        const low = std.ascii.toLower(c);
        if (!(std.ascii.isLower(low) or std.ascii.isDigit(c) or c == '.' or c == '-')) return false;
        if (c == '.') last_dot = i;
    }
    const dot = last_dot orelse return false;
    if (dot == 0 or dot + 1 >= t.len) return false;
    const last = t[dot + 1 ..];
    if (last.len < 2) return false;
    for (last) |c| if (!std.ascii.isAlphabetic(c)) return false;
    for (file_exts) |ext| {
        if (std.ascii.eqlIgnoreCase(last, ext)) return false;
    }
    return t[0] != '-' and t[0] != '.';
}

fn checkToken(gpa: Allocator, key: []const u8, raw: []const u8, out: *std.ArrayList([]u8)) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, raw, "'\"()[]");
    if (trimmed.len == 0) return;
    var token = trimmed;
    if (trimmed.len >= 2 and trimmed[0] == '<' and trimmed[trimmed.len - 1] == '>') {
        const inner = trimmed[1 .. trimmed.len - 1];
        var placeholder = inner.len > 0;
        for (inner) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) placeholder = false;
        }
        if (placeholder) return;
        token = inner;
    }
    const t = if (std.mem.lastIndexOfScalar(u8, token, '@')) |at| token[at + 1 ..] else token;
    if (!pathComponentsOk(t) and std.mem.indexOf(u8, t, "..") != null) {
        try out.append(gpa, try std.fmt.allocPrint(
            gpa,
            "{s}: path `{s}` is not under /opt, /srv or /scratch and not a placeholder",
            .{ key, t },
        ));
        return;
    }
    if (std.mem.startsWith(u8, t, "/")) {
        if (!pathOk(t)) {
            try out.append(gpa, try std.fmt.allocPrint(
                gpa,
                "{s}: path `{s}` is not under /opt, /srv or /scratch and not a placeholder",
                .{ key, t },
            ));
        }
    } else if (looksLikeHost(t) and !hostOk(t)) {
        try out.append(gpa, try std.fmt.allocPrint(
            gpa,
            "{s}: host `{s}` is not under example.org or .invalid",
            .{ key, t },
        ));
    }
}

fn checkValue(gpa: Allocator, key: []const u8, v: []const u8, deny: []const []const u8, out: *std.ArrayList([]u8)) Allocator.Error!void {
    for (deny) |d| {
        if (std.mem.indexOf(u8, v, d) != null) {
            try out.append(gpa, try std.fmt.allocPrint(
                gpa,
                "{s}: value contains the denied text `{s}`",
                .{ key, d },
            ));
        }
    }
    var words = std.mem.tokenizeAny(u8, v, " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.indexOf(u8, word, "://")) |sep| {
            const rest = word[sep + 3 ..];
            const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
            const authority = rest[0..auth_end];
            const host_port = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
            const host = if (std.mem.indexOfScalar(u8, host_port, ':')) |col| host_port[0..col] else host_port;
            if (!hostOk(host)) {
                try out.append(gpa, try std.fmt.allocPrint(
                    gpa,
                    "{s}: host `{s}` is not under example.org or .invalid",
                    .{ key, host },
                ));
            }
            continue;
        }
        var parts = std.mem.splitAny(u8, word, ":,=;");
        while (parts.next()) |raw| {
            try checkToken(gpa, key, raw, out);
        }
    }
}

fn walk(gpa: Allocator, key: []const u8, v: zc.toml.Value, deny: []const []const u8, out: *std.ArrayList([]u8)) Allocator.Error!void {
    switch (v) {
        .string => |s| try checkValue(gpa, key, s, deny, out),
        .array => |arr| {
            for (arr) |item| try walk(gpa, key, item, deny, out);
        },
        .table => |tbl| {
            // Walk in deterministic sorted key order.
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(gpa);
            for (tbl.entries) |entry| try keys.append(gpa, entry.key);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);
            for (keys.items) |k| {
                const child = tbl.get(k).?;
                const kk = if (key.len == 0)
                    try gpa.dupe(u8, k)
                else
                    try std.fmt.allocPrint(gpa, "{s}.{s}", .{ key, k });
                defer gpa.free(kk);
                try walk(gpa, kk, child, deny, out);
            }
        },
        else => {},
    }
}

pub fn lintExampleWith(gpa: Allocator, text: []const u8, deny: []const []const u8) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |m| gpa.free(m);
        out.deinit(gpa);
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var diag: zc.toml.Diagnostic = .{};
    const root = zc.toml.parse(arena_state.allocator(), text, &diag) catch {
        const msg = try std.fmt.allocPrint(gpa, "not valid TOML: {s}", .{diag.msg});
        try out.append(gpa, msg);
        return out.toOwnedSlice(gpa);
    };
    try walk(gpa, "", .{ .table = root }, deny, &out);
    return out.toOwnedSlice(gpa);
}

pub fn lintExample(gpa: Allocator, text: []const u8) Allocator.Error![][]u8 {
    return lintExampleWith(gpa, text, &.{});
}

pub fn denyFromEnv(gpa: Allocator, env_map: zc.env.Env) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    const raw = env_map.get("EB_PIPELINE_LINT_DENY") orelse return out.toOwnedSlice(gpa);
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len > 0) try out.append(gpa, try gpa.dupe(u8, trimmed));
    }
    return out.toOwnedSlice(gpa);
}

test "lintExample accepts neutral placeholders and rejects site values" {
    const gpa = std.testing.allocator;
    const good =
        \\a = "/opt/eb/sources"
        \\b = ["/scratch/x:/srv/y"]
        \\c = "<scratch>/tmp"
        \\d = "-p batch -N 1 -t 15:00"
        \\e = "https://example.org/x"
        \\f = "user@node.example.org"
        \\g = "foss/2026.1 GCC:-march=x86-64-v3 Foo-1.0-foss-2025a.eb"
        \\h = "https://user:password@hooks.example.org/x"
        \\
    ;
    const good_hits = try lintExample(gpa, good);
    defer {
        for (good_hits) |m| gpa.free(m);
        gpa.free(good_hits);
    }
    try std.testing.expectEqual(@as(usize, 0), good_hits.len);

    const bad =
        \\a = "/home/builder/eb"
        \\b = "login.cluster.net"
        \\c = "https://git.corp.example.com/x"
        \\d = "-o /projects/lab/x"
        \\
    ;
    const bad_hits = try lintExample(gpa, bad);
    defer {
        for (bad_hits) |m| gpa.free(m);
        gpa.free(bad_hits);
    }
    try std.testing.expectEqual(@as(usize, 4), bad_hits.len);
}

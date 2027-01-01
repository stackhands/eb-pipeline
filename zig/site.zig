//! Site file loading, `EB_PIPELINE__*` environment overrides, strict TOML
//! schema decoding (`deny_unknown_fields`), and semantic validation
//! (matches `src/site.rs`), powered by `zig_common.toml`.
const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");
const tools_mod = @import("tools.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const override_prefix = "EB_PIPELINE__";
const env_overrides_key = "site.env_overrides";

pub const EnvPair = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParseResult = union(enum) {
    ok: schema.Site,
    err: []u8,
};

/// Mutable TOML AST node supporting full `u64` range (for `EB_PIPELINE__*` overrides).
const Node = union(enum) {
    string: []const u8,
    integer: i64,
    whole: u64,
    float: f64,
    boolean: bool,
    datetime: []const u8,
    array: std.ArrayList(Node),
    table: std.StringArrayHashMapUnmanaged(Node),

    fn fromToml(arena: Allocator, v: zc.toml.Value) Allocator.Error!Node {
        return switch (v) {
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            .integer => |n| .{ .integer = n },
            .float => |f| .{ .float = f },
            .boolean => |b| .{ .boolean = b },
            .offset_datetime => |odt| .{ .datetime = try formatOffsetDateTime(arena, odt) },
            .local_datetime => |dt| .{ .datetime = try std.fmt.allocPrint(arena, "{s}T{s}", .{ try formatTomlDate(arena, dt.date), try formatTomlTime(arena, dt.time) }) },
            .local_date => |d| .{ .datetime = try formatTomlDate(arena, d) },
            .local_time => |t| .{ .datetime = try formatTomlTime(arena, t) },
            .array => |arr| blk: {
                var out: std.ArrayList(Node) = .empty;
                try out.ensureTotalCapacity(arena, arr.len);
                for (arr) |item| out.appendAssumeCapacity(try fromToml(arena, item));
                break :blk .{ .array = out };
            },
            .table => |tbl| .{ .table = try tableFromToml(arena, tbl) },
        };
    }

    fn tableFromToml(arena: Allocator, tbl: zc.toml.Table) Allocator.Error!std.StringArrayHashMapUnmanaged(Node) {
        var map: std.StringArrayHashMapUnmanaged(Node) = .empty;
        try map.ensureTotalCapacity(arena, tbl.entries.len);
        for (tbl.entries) |e| {
            const k = try arena.dupe(u8, e.key);
            const v = try fromToml(arena, e.value);
            try map.put(arena, k, v);
        }
        return map;
    }
};

/// Load a site file from disk and apply `EB_PIPELINE__*` overrides from `env_map`.
/// All strings/slices inside the returned `Site` are allocated from `arena`.
pub fn load(arena: Allocator, path: []const u8, env_map: zc.env.Env) Allocator.Error!ParseResult {
    return loadFor(arena, path, env_map, null);
}

/// [`load`] for one build type: `[build_types.NAME]` of the file applies first.
pub fn loadFor(arena: Allocator, path: []const u8, env_map: zc.env.Env, build_type: ?[]const u8) Allocator.Error!ParseResult {
    const text = switch (try readText(arena, path)) {
        .ok => |t| t,
        .err => |m| return .{ .err = m },
    };
    return loadText(arena, text, env_map, build_type);
}

/// The bytes of a site file, or the message that says why they were not read.
pub const TextResult = union(enum) {
    /// The whole file, valid UTF-8.
    ok: []u8,
    /// The `cannot read` message.
    err: []u8,
};

/// Read a site file once, with the size limit and the messages of [`load`].
pub fn readText(arena: Allocator, path: []const u8) Allocator.Error!TextResult {
    const text = eb.readTextFile(arena, path, 16 * 1024 * 1024) catch |err| {
        const shown = try eb.displayLossy(arena, path);
        const detail = switch (err) {
            error.StreamTooLong => "file exceeds size limit",
            error.InvalidUtf8 => "stream did not contain valid UTF-8",
            error.OutOfMemory => return error.OutOfMemory,
            else => |se| try eb.formatOsError(arena, se),
        };
        return .{ .err = try std.fmt.allocPrint(arena, "cannot read {s}: {s}", .{ shown, detail }) };
    };
    return .{ .ok = text };
}

/// [`loadFor`] on `text`, the bytes of a site file that were already read.
/// Nothing is read from the site file's path.
pub fn loadText(arena: Allocator, text: []const u8, env_map: zc.env.Env, build_type: ?[]const u8) Allocator.Error!ParseResult {
    var vars: std.ArrayList(EnvPair) = .empty;
    for (env_map.entries) |entry_z| {
        const entry = std.mem.span(entry_z);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        if (!std.unicode.utf8ValidateSlice(name)) continue;
        if (!std.mem.startsWith(u8, name, override_prefix)) continue;
        const val = entry[eq + 1 ..];
        if (!std.unicode.utf8ValidateSlice(val)) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: an environment override must be valid UTF-8", .{name}) };
        }
        try vars.append(arena, .{ .name = name, .value = val });
    }
    return parseFor(arena, text, vars.items, build_type);
}

fn formatTomlDate(arena: Allocator, d: zc.toml.Date) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
}

fn formatTomlTime(arena: Allocator, t: zc.toml.Time) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}:{d:0>2}", .{ t.hour, t.minute, t.second });
}

fn formatOffsetDateTime(arena: Allocator, odt: zc.toml.OffsetDateTime) Allocator.Error![]u8 {
    const date = try formatTomlDate(arena, odt.date);
    const time = try formatTomlTime(arena, odt.time);
    if (odt.offset_minutes == 0) return std.fmt.allocPrint(arena, "{s}T{s}Z", .{ date, time });
    const neg = odt.offset_minutes < 0;
    const abs: i32 = if (neg) -@as(i32, odt.offset_minutes) else odt.offset_minutes;
    const hh: u32 = @intCast(@divTrunc(abs, 60));
    const mm: u32 = @intCast(@mod(abs, 60));
    return std.fmt.allocPrint(arena, "{s}T{s}{s}{d:0>2}:{d:0>2}", .{ date, time, if (neg) "-" else "+", hh, mm });
}

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!ParseResult {
    return parseFor(arena, text, &.{}, null);
}

pub fn parseWithOverrides(arena: Allocator, text: []const u8, vars: []const EnvPair) Allocator.Error!ParseResult {
    return parseFor(arena, text, vars, null);
}

/// [`parseWithOverrides`] for one build type. With `build_type` NAME and a
/// `[build_types.NAME]` table, its `install_root` and `set` apply before the
/// variables. A changed `filesystems.configs_repo` is resolved to its physical
/// path and every value that names the old tree is rewritten. No value of the
/// result may hold a `refuse_text` entry. A build type the file has no table
/// for changes nothing.
pub fn parseFor(arena: Allocator, text: []const u8, vars: []const EnvPair, build_type: ?[]const u8) Allocator.Error!ParseResult {
    var diag: zc.toml.Diagnostic = .{};
    const root_toml = zc.toml.parse(arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => return .{ .err = try std.fmt.allocPrint(arena, "invalid site file: {s} at {d}:{d}", .{ diag.msg, diag.line, diag.col }) },
    };

    var table = try Node.tableFromToml(arena, root_toml);
    const old_repo = configsRepo(&table);
    var refuse_text: []const []const u8 = &.{};
    var skip_rewrite: std.ArrayList([]const u8) = .empty;
    if (build_type) |name| {
        switch (try applyBuildType(arena, &table, name, &skip_rewrite)) {
            .ok => |rt| refuse_text = rt,
            .err => |m| return .{ .err = m },
        }
    }
    const has_overrides = vars.len > 0;
    var allowed: AllowedOverrides = .all;
    var env_set_repo = false;

    if (has_overrides) {
        const sorted = try arena.dupe(EnvPair, vars);
        std.mem.sort(EnvPair, sorted, {}, struct {
            fn lessThan(_: void, a: EnvPair, b: EnvPair) bool {
                const ord = std.mem.order(u8, a.name, b.name);
                if (ord != .eq) return ord == .lt;
                return std.mem.order(u8, a.value, b.value) == .lt;
            }
        }.lessThan);

        allowed = switch (try AllowedOverrides.of(arena, &table)) {
            .ok => |a| a,
            .err => |m| return .{ .err = m },
        };
        for (sorted) |pair| {
            if (try allowed.check(arena, pair.name)) |err_msg| {
                return .{ .err = err_msg };
            }
        }
        for (sorted) |pair| {
            if (overrideSetsRepo(pair.name)) env_set_repo = true;
            if (try applyOverride(arena, &table, pair.name, pair.value, &skip_rewrite)) |err_msg| {
                return .{ .err = err_msg };
            }
        }
    }

    if (try relocateConfigsRepo(arena, &table, old_repo, allowed, env_set_repo, skip_rewrite.items)) |err_msg| {
        return .{ .err = err_msg };
    }
    for (refuse_text) |t| {
        if (t.len == 0) continue;
        if (try findText(arena, &table, t)) |key| {
            return .{ .err = try std.fmt.allocPrint(arena, "build_types.{s}.refuse_text: `{s}` still holds `{s}`", .{ build_type.?, key, t }) };
        }
    }

    var err_msg: ?[]u8 = null;
    const site_val = decodeSite(arena, &table, &err_msg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Decode => {
            const prefix = if (has_overrides or build_type != null)
                "invalid site file after its overrides"
            else
                "invalid site file";
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: {s}", .{ prefix, err_msg orelse "decode error" }) };
        },
    };
    return .{ .ok = site_val };
}

const AllowedOverrides = union(enum) {
    all,
    none,
    keys: []const []const u8,

    fn of(arena: Allocator, table: *const std.StringArrayHashMapUnmanaged(Node)) Allocator.Error!union(enum) { ok: AllowedOverrides, err: []u8 } {
        const bad_msg = env_overrides_key ++ ": expected \"all\", \"none\" or an array of dotted keys";
        const site_node = table.get("site") orelse return .{ .ok = .all };
        const site_tbl = switch (site_node) {
            .table => |t| t,
            else => return .{ .ok = .all },
        };
        const val = site_tbl.get("env_overrides") orelse return .{ .ok = .all };
        return switch (val) {
            .string => |s| {
                if (std.mem.eql(u8, s, "all")) return .{ .ok = .all };
                if (std.mem.eql(u8, s, "none")) return .{ .ok = .none };
                return .{ .err = try arena.dupe(u8, bad_msg) };
            },
            .array => |arr| blk: {
                var keys: std.ArrayList([]const u8) = .empty;
                for (arr.items) |item| {
                    switch (item) {
                        .string => |s| try keys.append(arena, s),
                        else => return .{ .err = try arena.dupe(u8, bad_msg) },
                    }
                }
                break :blk .{ .ok = .{ .keys = try keys.toOwnedSlice(arena) } };
            },
            else => .{ .err = try arena.dupe(u8, bad_msg) },
        };
    }

    fn check(self: AllowedOverrides, arena: Allocator, name: []const u8) Allocator.Error!?[]u8 {
        const parts = switch (try overridePath(arena, name)) {
            .ok => |p| p,
            .err => |m| return m,
        };
        const key = try joinDot(arena, parts);
        if (std.mem.eql(u8, key, env_overrides_key)) {
            return try std.fmt.allocPrint(arena, "{s}: {s} is set in the site file only", .{ name, env_overrides_key });
        }
        switch (self) {
            .all => return null,
            .none => return try std.fmt.allocPrint(arena, "{s}: {s} = \"none\" in the site file allows no {s}* variable; unset it", .{ name, env_overrides_key, override_prefix }),
            .keys => |ks| {
                for (ks) |k| if (std.mem.eql(u8, k, key)) return null;
                return try std.fmt.allocPrint(arena, "{s}: {s} in the site file does not list `{s}`; unset the variable or list the key", .{ name, env_overrides_key, key });
            },
        }
    }
};

fn overridePath(arena: Allocator, name: []const u8) Allocator.Error!union(enum) { ok: [][]u8, err: []u8 } {
    const rest = if (std.mem.startsWith(u8, name, override_prefix)) name[override_prefix.len..] else name;
    var parts: std.ArrayList([]u8) = .empty;
    var it = std.mem.splitSequence(u8, rest, "__");
    while (it.next()) |raw_part| {
        if (raw_part.len == 0) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: an override names SECTION__KEY in letters, digits and single underscores", .{name}) };
        }
        const lower = try arena.alloc(u8, raw_part.len);
        for (raw_part, 0..) |c, idx| {
            const lc = std.ascii.toLower(c);
            if (!(std.ascii.isLower(lc) or std.ascii.isDigit(lc) or lc == '_')) {
                return .{ .err = try std.fmt.allocPrint(arena, "{s}: an override names SECTION__KEY in letters, digits and single underscores", .{name}) };
            }
            lower[idx] = lc;
        }
        try parts.append(arena, lower);
    }
    return .{ .ok = try parts.toOwnedSlice(arena) };
}

fn joinDot(arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts, 0..) |p, idx| {
        if (idx > 0) try out.append(arena, '.');
        try out.appendSlice(arena, p);
    }
    return out.toOwnedSlice(arena);
}

fn overrideValue(arena: Allocator, raw: []const u8) Allocator.Error!Node {
    const trimmed = std.mem.trim(u8, raw, " \t");
    // Preserve pure unsigned decimal integers past i64::MAX up to u64::MAX.
    if (trimmed.len > 0 and std.ascii.isDigit(trimmed[0])) {
        var all_digits = true;
        for (trimmed) |c| if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        };
        if (all_digits) {
            if (std.fmt.parseInt(u64, trimmed, 10)) |u| {
                if (u > @as(u64, @intCast(std.math.maxInt(i64)))) {
                    return .{ .whole = u };
                }
            } else |_| {}
        }
    }
    const snippet = try std.fmt.allocPrint(arena, "v = {s}\n", .{raw});
    if (zc.toml.parse(arena, snippet, null)) |tbl| {
        if (tbl.get("v")) |val| {
            return try Node.fromToml(arena, val);
        }
    } else |_| {}
    return .{ .string = try arena.dupe(u8, raw) };
}

fn applyOverride(arena: Allocator, table: *std.StringArrayHashMapUnmanaged(Node), name: []const u8, raw: []const u8, skip: *std.ArrayList([]const u8)) Allocator.Error!?[]u8 {
    const path = switch (try overridePath(arena, name)) {
        .ok => |p| p,
        .err => |m| return m,
    };
    const full = try joinDot(arena, path);
    eb.logPrint("INFO [site] -: {s} set from {s}", .{ full, name });
    return setAt(arena, table, path, name, try overrideValue(arena, raw), skip);
}

/// Set the value at `path`, creating missing tables. `name` labels an error.
fn setAt(arena: Allocator, table: *std.StringArrayHashMapUnmanaged(Node), path: []const []const u8, name: []const u8, value: Node, skip: *std.ArrayList([]const u8)) Allocator.Error!?[]u8 {
    const parents = path[0 .. path.len - 1];
    const last = path[path.len - 1];
    var here = table;
    for (parents, 0..) |part, i| {
        const gop = try here.getOrPut(arena, part);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .table = .empty };
        }
        switch (gop.value_ptr.*) {
            .table => |*t| here = t,
            else => {
                const sub = try joinDot(arena, path[0 .. i + 1]);
                return try std.fmt.allocPrint(arena, "{s}: `{s}` is not a table; an override cannot reach inside it", .{ name, sub });
            },
        }
    }
    if (here.get(last)) |existing| {
        switch (existing) {
            .array => |a| {
                for (a.items) |x| {
                    if (x == .table) {
                        const full = try joinDot(arena, path);
                        return try std.fmt.allocPrint(arena, "{s}: `{s}` is an array of tables; set it in the site file", .{ name, full });
                    }
                }
            },
            .table => {
                const full = try joinDot(arena, path);
                return try std.fmt.allocPrint(arena, "{s}: `{s}` is a table; name one of its keys", .{ name, full });
            },
            else => {},
        }
    }
    try here.put(arena, last, value);
    if (value == .string) try skip.append(arena, value.string);
    return null;
}

fn cloneNode(arena: Allocator, n: Node) Allocator.Error!Node {
    return switch (n) {
        .array => |a| blk: {
            var out: std.ArrayList(Node) = .empty;
            for (a.items) |item| try out.append(arena, try cloneNode(arena, item));
            break :blk .{ .array = out };
        },
        .table => |t| blk: {
            var out: std.StringArrayHashMapUnmanaged(Node) = .empty;
            var it = t.iterator();
            while (it.next()) |e| try out.put(arena, e.key_ptr.*, try cloneNode(arena, e.value_ptr.*));
            break :blk .{ .table = out };
        },
        else => n,
    };
}

fn configsRepo(table: *const std.StringArrayHashMapUnmanaged(Node)) ?[]const u8 {
    const fs = table.get("filesystems") orelse return null;
    const t = switch (fs) {
        .table => |tbl| tbl,
        else => return null,
    };
    const v = t.get("configs_repo") orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

const BuildTypeApply = union(enum) { ok: []const []const u8, err: []u8 };

fn applyBuildType(arena: Allocator, table: *std.StringArrayHashMapUnmanaged(Node), name: []const u8, skip: *std.ArrayList([]const u8)) Allocator.Error!BuildTypeApply {
    const bt_node = table.getPtr("build_types") orelse return .{ .ok = &.{} };
    const bt_tbl = switch (bt_node.*) {
        .table => |*t| t,
        else => return .{ .ok = &.{} },
    };
    const one = bt_tbl.getPtr(name) orelse return .{ .ok = &.{} };
    const one_tbl = switch (one.*) {
        .table => |*t| t,
        else => return .{ .err = try std.fmt.allocPrint(arena, "build_types.{s}: expected table", .{name}) },
    };
    var err_msg: ?[]u8 = null;
    const bt = decodeSiteBuildType(arena, one_tbl, name, &err_msg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Decode => return .{ .err = err_msg orelse try std.fmt.allocPrint(arena, "build_types.{s}: decode error", .{name}) },
    };
    if (bt.install_root) |root| {
        const root_node: Node = .{ .string = root };
        if (table.getPtr("filesystems")) |fsn| {
            switch (fsn.*) {
                .table => |*ft| try ft.put(arena, "install_root", root_node),
                else => return .{ .err = try std.fmt.allocPrint(arena, "build_types.{s}.install_root: filesystems is not a table", .{name}) },
            }
        } else {
            var fs: std.StringArrayHashMapUnmanaged(Node) = .empty;
            try fs.put(arena, "install_root", root_node);
            try table.put(arena, "filesystems", .{ .table = fs });
        }
        try skip.append(arena, root);
        if (table.getPtr("targets")) |tn| {
            switch (tn.*) {
                .array => |targets| {
                    for (targets.items) |*item| {
                        switch (item.*) {
                            .table => |*t| {
                                for ([_][]const u8{ "site_prefix", "software_root", "modules_root" }) |key| {
                                    if (t.getPtr(key)) |slot| slot.* = root_node;
                                }
                                if (t.getPtr("fetch_profile")) |fp| {
                                    switch (fp.*) {
                                        .table => |*p| if (p.getPtr("software_prefix")) |slot| {
                                            slot.* = root_node;
                                        },
                                        else => {},
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                },
                else => {},
            }
        }
    }
    if (one_tbl.getPtr("set")) |setn| {
        switch (setn.*) {
            .table => |*st| {
                var it = st.iterator();
                while (it.next()) |e| {
                    const key = e.key_ptr.*;
                    var parts: std.ArrayList([]const u8) = .empty;
                    var pit = std.mem.splitScalar(u8, key, '.');
                    while (pit.next()) |p| try parts.append(arena, p);
                    if (!schema.buildTypeSetKeyOk(key)) {
                        return .{ .err = try std.fmt.allocPrint(arena, "build_types.{s}: set: `{s}` is not a key a build type sets", .{ name, key }) };
                    }
                    eb.logPrint("INFO [site] -: {s} set by build type {s}", .{ key, name });
                    const label = try std.fmt.allocPrint(arena, "build_types.{s}.set.\"{s}\"", .{ name, key });
                    if (try setAt(arena, table, parts.items, label, try cloneNode(arena, e.value_ptr.*), skip)) |msg| {
                        return .{ .err = msg };
                    }
                }
            },
            else => {},
        }
    }
    return .{ .ok = bt.refuse_text };
}

fn overrideSetsRepo(name: []const u8) bool {
    return std.mem.endsWith(u8, name, "FILESYSTEMS__CONFIGS_REPO") or std.mem.eql(u8, name, "filesystems.configs_repo");
}

fn stripRepoSlash(s: []const u8) []const u8 {
    if (s.len <= 1) return s;
    var end = s.len;
    while (end > 1 and s[end - 1] == '/') end -= 1;
    return s[0..end];
}

fn relocateConfigsRepo(
    arena: Allocator,
    table: *std.StringArrayHashMapUnmanaged(Node),
    old_repo: ?[]const u8,
    allowed: AllowedOverrides,
    env_set_repo: bool,
    skip: []const []const u8,
) Allocator.Error!?[]u8 {
    const old = old_repo orelse return null;
    const new = configsRepo(table) orelse return null;
    const old_s = stripRepoSlash(old);
    const new_s = stripRepoSlash(new);
    if (old_s.len == 0) return try arena.dupe(u8, "filesystems.configs_repo: the previous root is empty");
    if (std.mem.eql(u8, old_s, new_s)) return null;
    if (new.len == 0 or new[0] != '/') {
        return try std.fmt.allocPrint(arena, "filesystems.configs_repo: `{s}` is not an absolute path", .{new});
    }
    if (env_set_repo) {
        switch (allowed) {
            .all => {},
            else => return try arena.dupe(u8, "filesystems.configs_repo: an environment override rewrites every path under the repository; set site.env_overrides to \"all\" or change the root in the site file"),
        }
    }
    const physical = eb.realpathAlloc(arena, new) catch |err| {
        const detail = try eb.formatOsError(arena, err);
        return try std.fmt.allocPrint(arena, "filesystems.configs_repo: cannot resolve {s}: {s}", .{ new, detail });
    };
    const phys_s = stripRepoSlash(physical);
    if (try rebase(arena, table, old_s, phys_s, skip)) |left| {
        return try std.fmt.allocPrint(arena, "filesystems.configs_repo: `{s}` leaves {s}", .{ left, phys_s });
    }
    if (table.getPtr("filesystems")) |fsn| {
        switch (fsn.*) {
            .table => |*ft| try ft.put(arena, "configs_repo", .{ .string = phys_s }),
            else => {},
        }
    }
    return null;
}

fn sameSlice(skip: []const []const u8, s: []const u8) bool {
    for (skip) |k| if (k.ptr == s.ptr and k.len == s.len) return true;
    return false;
}

fn rebase(arena: Allocator, table: *std.StringArrayHashMapUnmanaged(Node), old: []const u8, new: []const u8, skip: []const []const u8) Allocator.Error!?[]const u8 {
    var it = table.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "build_types")) continue;
        if (try rebaseNode(arena, e.value_ptr, old, new, skip)) |left| return left;
    }
    return null;
}

fn rebaseNode(arena: Allocator, n: *Node, old: []const u8, new: []const u8, skip: []const []const u8) Allocator.Error!?[]const u8 {
    switch (n.*) {
        .string => |s| {
            if (sameSlice(skip, s)) return null;
            if (rebaseString(arena, s, old, new) catch |err| switch (err) {
                error.RepoEscape => return s,
                else => |e| return e,
            }) |moved| {
                n.* = .{ .string = moved };
            }
        },
        .array => |*a| {
            for (a.items) |*item| if (try rebaseNode(arena, item, old, new, skip)) |left| return left;
        },
        .table => |*t| {
            var it = t.iterator();
            while (it.next()) |e| if (try rebaseNode(arena, e.value_ptr, old, new, skip)) |left| return left;
        },
        else => {},
    }
    return null;
}

fn rebaseString(arena: Allocator, s: []const u8, old: []const u8, new: []const u8) (Allocator.Error || error{RepoEscape})!?[]u8 {
    var any = false;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |p| {
        switch (try movedPart(arena, p, old, new)) {
            .keep => {},
            .moved => any = true,
            .escape => return error.RepoEscape,
        }
    }
    if (!any) return null;
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |p| {
        if (!first) try out.append(arena, ':');
        first = false;
        switch (try movedPart(arena, p, old, new)) {
            .keep => try out.appendSlice(arena, p),
            .moved => |m| try out.appendSlice(arena, m),
            .escape => return error.RepoEscape,
        }
    }
    return try out.toOwnedSlice(arena);
}

const PartMove = union(enum) { keep, moved: []u8, escape };

fn movedPart(arena: Allocator, part: []const u8, old: []const u8, new: []const u8) Allocator.Error!PartMove {
    const old_s = stripRepoSlash(old);
    const new_s = stripRepoSlash(new);
    if (old_s.len == 0) return .keep;
    if (!std.mem.startsWith(u8, part, old_s)) return .keep;
    const tail = part[old_s.len..];
    if (tail.len != 0 and !std.mem.startsWith(u8, tail, "/")) return .keep;
    if (hasParentDirComponent(tail)) return .escape;
    const joined = try std.fmt.allocPrint(arena, "{s}{s}", .{ new_s, tail });
    const cleaned = (try lexicalAbsolute(arena, joined)) orelse return .escape;
    const under = std.mem.eql(u8, cleaned, new_s) or (std.mem.startsWith(u8, cleaned, new_s) and cleaned.len > new_s.len and cleaned[new_s.len] == '/');
    if (!under) return .escape;
    return .{ .moved = cleaned };
}

fn lexicalAbsolute(arena: Allocator, path: []const u8) Allocator.Error!?[]u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, c);
    }
    if (parts.items.len == 0) return try arena.dupe(u8, "/");
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |p| {
        try out.append(arena, '/');
        try out.appendSlice(arena, p);
    }
    return try out.toOwnedSlice(arena);
}

fn findText(arena: Allocator, table: *const std.StringArrayHashMapUnmanaged(Node), text: []const u8) Allocator.Error!?[]u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = table.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "build_types")) continue;
        try keys.append(arena, e.key_ptr.*);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    for (keys.items) |k| {
        if (try findTextNode(arena, k, table.getPtr(k).?, text)) |found| return found;
    }
    return null;
}

fn findTextNode(arena: Allocator, key: []const u8, n: *const Node, text: []const u8) Allocator.Error!?[]u8 {
    switch (n.*) {
        .string => |s| {
            if (std.mem.indexOf(u8, s, text) != null) return try arena.dupe(u8, key);
            return null;
        },
        .array => |a| {
            for (a.items, 0..) |*item, i| {
                const child = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ key, i });
                if (try findTextNode(arena, child, item, text)) |found| return found;
            }
            return null;
        },
        .table => |t| {
            var keys: std.ArrayList([]const u8) = .empty;
            var it = t.iterator();
            while (it.next()) |e| try keys.append(arena, e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            for (keys.items) |k| {
                const child = try std.fmt.allocPrint(arena, "{s}.{s}", .{ key, k });
                if (try findTextNode(arena, child, t.getPtr(k).?, text)) |found| return found;
            }
            return null;
        },
        else => return null,
    }
}

// ---------- Strict Schema Decoding ----------

const DecodeErr = Allocator.Error || error{Decode};

fn fail(arena: Allocator, err_out: *?[]u8, comptime fmt: []const u8, args: anytype) DecodeErr {
    err_out.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.Decode;
}

fn checkUnknownKeys(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), allowed: []const schema.FieldDoc, ctx: []const u8, err_out: *?[]u8) DecodeErr!void {
    var it = tbl.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        var found = false;
        for (allowed) |f| {
            if (std.mem.eql(u8, f.key, k)) {
                found = true;
                break;
            }
        }
        if (!found) {
            var expected: std.ArrayList(u8) = .empty;
            if (allowed.len > 0) {
                try expected.appendSlice(arena, ", expected one of ");
                for (allowed, 0..) |f, idx| {
                    if (idx > 0) try expected.appendSlice(arena, ", ");
                    try expected.print(arena, "`{s}`", .{f.key});
                }
            }
            if (ctx.len == 0) {
                return fail(arena, err_out, "\nunknown field `{s}`{s}", .{ k, expected.items });
            }
            return fail(arena, err_out, "{s}:\nunknown field `{s}`{s}", .{ ctx, k, expected.items });
        }
    }
}

fn reqString(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr![]const u8 {
    const v = tbl.get(key) orelse return fail(arena, err_out, "missing field `{s}` in {s}", .{ key, ctx });
    return switch (v) {
        .string => |s| s,
        else => fail(arena, err_out, "{s}.{s}: expected string", .{ ctx, key }),
    };
}

fn optString(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?[]const u8 {
    const v = tbl.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => fail(arena, err_out, "{s}.{s}: expected string", .{ ctx, key }),
    };
}

fn optStringDefault(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr![]const u8 {
    return (try optString(arena, tbl, key, ctx, err_out)) orelse default_val;
}

fn optBool(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?bool {
    const v = tbl.get(key) orelse return null;
    return switch (v) {
        .boolean => |b| b,
        else => fail(arena, err_out, "{s}.{s}: expected boolean", .{ ctx, key }),
    };
}

fn optBoolDefault(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: bool, ctx: []const u8, err_out: *?[]u8) DecodeErr!bool {
    return (try optBool(arena, tbl, key, ctx, err_out)) orelse default_val;
}

fn asU64(v: Node) ?u64 {
    return switch (v) {
        .integer => |n| if (n >= 0) @as(u64, @intCast(n)) else null,
        .whole => |u| u,
        else => null,
    };
}

fn asU32(v: Node) ?u32 {
    const u = asU64(v) orelse return null;
    if (u > std.math.maxInt(u32)) return null;
    return @intCast(u);
}

fn asI32(v: Node) ?i32 {
    return switch (v) {
        .integer => |n| if (n >= std.math.minInt(i32) and n <= std.math.maxInt(i32)) @intCast(n) else null,
        else => null,
    };
}

fn reqU32(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!u32 {
    const v = tbl.get(key) orelse return fail(arena, err_out, "missing field `{s}` in {s}", .{ key, ctx });
    return asU32(v) orelse fail(arena, err_out, "{s}.{s}: expected non-negative 32-bit integer", .{ ctx, key });
}

fn optU32(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?u32 {
    const v = tbl.get(key) orelse return null;
    return asU32(v) orelse fail(arena, err_out, "{s}.{s}: expected non-negative 32-bit integer", .{ ctx, key });
}

fn optU32Default(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: u32, ctx: []const u8, err_out: *?[]u8) DecodeErr!u32 {
    return (try optU32(arena, tbl, key, ctx, err_out)) orelse default_val;
}

fn reqU64(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!u64 {
    const v = tbl.get(key) orelse return fail(arena, err_out, "missing field `{s}` in {s}", .{ key, ctx });
    return asU64(v) orelse fail(arena, err_out, "{s}.{s}: expected non-negative integer", .{ ctx, key });
}

fn optU64(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?u64 {
    const v = tbl.get(key) orelse return null;
    return asU64(v) orelse fail(arena, err_out, "{s}.{s}: expected non-negative integer", .{ ctx, key });
}

fn optU64Default(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: u64, ctx: []const u8, err_out: *?[]u8) DecodeErr!u64 {
    return (try optU64(arena, tbl, key, ctx, err_out)) orelse default_val;
}

fn optI32Default(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: i32, ctx: []const u8, err_out: *?[]u8) DecodeErr!i32 {
    const v = tbl.get(key) orelse return default_val;
    return asI32(v) orelse fail(arena, err_out, "{s}.{s}: expected 32-bit integer", .{ ctx, key });
}

fn optStringArray(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?[]const []const u8 {
    const v = tbl.get(key) orelse return null;
    const arr = switch (v) {
        .array => |a| a,
        else => return fail(arena, err_out, "{s}.{s}: expected array of string", .{ ctx, key }),
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (arr.items) |item| {
        switch (item) {
            .string => |s| try out.append(arena, s),
            else => return fail(arena, err_out, "{s}.{s}: expected array of string", .{ ctx, key }),
        }
    }
    return try out.toOwnedSlice(arena);
}

fn optStringArrayDefault(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, default_val: []const []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr![]const []const u8 {
    return (try optStringArray(arena, tbl, key, ctx, err_out)) orelse default_val;
}

fn optTable(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!?*const std.StringArrayHashMapUnmanaged(Node) {
    const ptr = tbl.getPtr(key) orelse return null;
    return switch (ptr.*) {
        .table => |*t| t,
        else => fail(arena, err_out, "{s}.{s}: expected table", .{ ctx, key }),
    };
}

fn reqTable(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!*const std.StringArrayHashMapUnmanaged(Node) {
    const ptr = tbl.getPtr(key) orelse return fail(arena, err_out, "missing field `{s}` in {s}", .{ key, ctx });
    return switch (ptr.*) {
        .table => |*t| t,
        else => fail(arena, err_out, "{s}.{s}: expected table", .{ ctx, key }),
    };
}

fn decodeStringMap(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.StringMap {
    var entries: std.ArrayList(schema.StringMap.Entry) = .empty;
    var it = tbl.iterator();
    while (it.next()) |e| {
        const val = switch (e.value_ptr.*) {
            .string => |s| s,
            else => return fail(arena, err_out, "{s}.{s}: expected string", .{ ctx, e.key_ptr.* }),
        };
        try entries.append(arena, .{ .key = e.key_ptr.*, .value = val });
    }
    std.mem.sort(schema.StringMap.Entry, entries.items, {}, struct {
        fn lt(_: void, a: schema.StringMap.Entry, b: schema.StringMap.Entry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

fn optStringMap(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.StringMap {
    const sub = (try optTable(arena, tbl, key, ctx, err_out)) orelse return .{};
    const sub_ctx = try std.fmt.allocPrint(arena, "{s}.{s}", .{ ctx, key });
    return decodeStringMap(arena, sub, sub_ctx, err_out);
}

fn optNestedStringMap(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.NestedStringMap {
    const sub = (try optTable(arena, tbl, key, ctx, err_out)) orelse return .{};
    var entries: std.ArrayList(schema.NestedStringMap.Entry) = .empty;
    var it = sub.iterator();
    while (it.next()) |e| {
        const inner = switch (e.value_ptr.*) {
            .table => |*t| t,
            else => return fail(arena, err_out, "{s}.{s}.{s}: expected table", .{ ctx, key, e.key_ptr.* }),
        };
        const sub_ctx = try std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ ctx, key, e.key_ptr.* });
        try entries.append(arena, .{
            .key = e.key_ptr.*,
            .value = try decodeStringMap(arena, inner, sub_ctx, err_out),
        });
    }
    std.mem.sort(schema.NestedStringMap.Entry, entries.items, {}, struct {
        fn lt(_: void, a: schema.NestedStringMap.Entry, b: schema.NestedStringMap.Entry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

fn optU32Map(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.U32Map {
    const sub = (try optTable(arena, tbl, key, ctx, err_out)) orelse return .{};
    var entries: std.ArrayList(schema.U32Map.Entry) = .empty;
    var it = sub.iterator();
    while (it.next()) |e| {
        const val = asU32(e.value_ptr.*) orelse return fail(arena, err_out, "{s}.{s}.{s}: expected non-negative 32-bit integer", .{ ctx, key, e.key_ptr.* });
        try entries.append(arena, .{ .key = e.key_ptr.*, .value = val });
    }
    std.mem.sort(schema.U32Map.Entry, entries.items, {}, struct {
        fn lt(_: void, a: schema.U32Map.Entry, b: schema.U32Map.Entry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

fn optProbeMap(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.ProbeMap {
    const sub = (try optTable(arena, tbl, key, ctx, err_out)) orelse return .{};
    var entries: std.ArrayList(schema.ProbeMap.Entry) = .empty;
    var it = sub.iterator();
    while (it.next()) |e| {
        const cmd: schema.ProbeCommand = switch (e.value_ptr.*) {
            .string => |s| .{ .text = s },
            .array => |a| blk: {
                var items: std.ArrayList([]const u8) = .empty;
                for (a.items) |x| {
                    switch (x) {
                        .string => |s| try items.append(arena, s),
                        else => return fail(arena, err_out, "{s}.{s}.{s}: expected array of string", .{ ctx, key, e.key_ptr.* }),
                    }
                }
                break :blk .{ .argv = try items.toOwnedSlice(arena) };
            },
            else => return fail(arena, err_out, "{s}.{s}.{s}: expected array of string", .{ ctx, key, e.key_ptr.* }),
        };
        try entries.append(arena, .{ .key = e.key_ptr.*, .value = cmd });
    }
    std.mem.sort(schema.ProbeMap.Entry, entries.items, {}, struct {
        fn lt(_: void, a: schema.ProbeMap.Entry, b: schema.ProbeMap.Entry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

fn nodeToTomlVal(arena: Allocator, n: Node) Allocator.Error!schema.TomlVal {
    return switch (n) {
        .string => |s| .{ .string = s },
        .integer => |i| .{ .integer = i },
        .whole => |u| .{ .whole = u },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .datetime => |d| .{ .datetime = d },
        .array => |a| blk: {
            var items: std.ArrayList(schema.TomlVal) = .empty;
            for (a.items) |item| try items.append(arena, try nodeToTomlVal(arena, item));
            break :blk .{ .array = try items.toOwnedSlice(arena) };
        },
        .table => |t| blk: {
            var pairs: std.ArrayList(schema.TomlPair) = .empty;
            var it = t.iterator();
            while (it.next()) |e| {
                try pairs.append(arena, .{ .key = e.key_ptr.*, .value = try nodeToTomlVal(arena, e.value_ptr.*) });
            }
            std.mem.sort(schema.TomlPair, pairs.items, {}, struct {
                fn lt(_: void, a: schema.TomlPair, b: schema.TomlPair) bool {
                    return std.mem.order(u8, a.key, b.key) == .lt;
                }
            }.lt);
            break :blk .{ .table = try pairs.toOwnedSlice(arena) };
        },
    };
}

fn decodeSiteBuildType(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), name: []const u8, err_out: *?[]u8) DecodeErr!schema.SiteBuildType {
    const ctx = try std.fmt.allocPrint(arena, "build_types.{s}", .{name});
    try checkUnknownKeys(arena, tbl, &schema.SiteBuildType.fields, ctx, err_out);
    var set: std.ArrayList(schema.TomlPair) = .empty;
    if (try optTable(arena, tbl, "set", ctx, err_out)) |st| {
        var it = st.iterator();
        while (it.next()) |e| {
            try set.append(arena, .{ .key = e.key_ptr.*, .value = try nodeToTomlVal(arena, e.value_ptr.*) });
        }
        std.mem.sort(schema.TomlPair, set.items, {}, struct {
            fn lt(_: void, a: schema.TomlPair, b: schema.TomlPair) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.lt);
    }
    return .{
        .install_root = try optString(arena, tbl, "install_root", ctx, err_out),
        .set = try set.toOwnedSlice(arena),
        .refuse_text = try optStringArrayDefault(arena, tbl, "refuse_text", &.{}, ctx, err_out),
        .refuse_options = try optStringArrayDefault(arena, tbl, "refuse_options", &.{}, ctx, err_out),
        .refuse_easyconfigs = try optStringArrayDefault(arena, tbl, "refuse_easyconfigs", &.{}, ctx, err_out),
    };
}

fn decodeModuleEnv(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), err_out: *?[]u8) DecodeErr!schema.ModuleEnv {
    try checkUnknownKeys(arena, tbl, &schema.ModuleEnv.fields, "modules.env[]", err_out);
    const set_tbl = try reqTable(arena, tbl, "set", "modules.env[]", err_out);
    return .{
        .module = try reqString(arena, tbl, "module", "modules.env[]", err_out),
        .provider = try optString(arena, tbl, "provider", "modules.env[]", err_out),
        .reason = try reqString(arena, tbl, "reason", "modules.env[]", err_out),
        .set = try decodeStringMap(arena, set_tbl, "modules.env[].set", err_out),
    };
}

fn optStringListMap(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), key: []const u8, ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.StringListMap {
    const sub = (try optTable(arena, tbl, key, ctx, err_out)) orelse return .{};
    var entries: std.ArrayList(schema.StringListMap.Entry) = .empty;
    var it = sub.iterator();
    while (it.next()) |e| {
        const arr = switch (e.value_ptr.*) {
            .array => |a| a,
            else => return fail(arena, err_out, "{s}.{s}.{s}: expected array of string", .{ ctx, key, e.key_ptr.* }),
        };
        var items: std.ArrayList([]const u8) = .empty;
        for (arr.items) |x| {
            switch (x) {
                .string => |s| try items.append(arena, s),
                else => return fail(arena, err_out, "{s}.{s}.{s}: expected array of string", .{ ctx, key, e.key_ptr.* }),
            }
        }
        try entries.append(arena, .{ .key = e.key_ptr.*, .value = try items.toOwnedSlice(arena) });
    }
    std.mem.sort(schema.StringListMap.Entry, entries.items, {}, struct {
        fn lt(_: void, a: schema.StringListMap.Entry, b: schema.StringListMap.Entry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

/// Serialize an arbitrary TOML `Node` table to compact JSON with sorted keys
/// (for `targets[].fetch_profile` -> `EB_PIPELINE_FETCH_PROFILE`).
fn writeNodeJson(out: *std.ArrayList(u8), arena: Allocator, node: Node) Allocator.Error!void {
    switch (node) {
        .string => |s| try eb.writeJsonString(out, arena, s),
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .whole => |u| try out.print(arena, "{d}", .{u}),
        .float => |f| {
            if (!std.math.isFinite(f)) {
                try out.appendSlice(arena, "null");
            } else {
                try out.print(arena, "{d}", .{f});
            }
        },
        .boolean => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .datetime => |dt| try eb.writeJsonString(out, arena, dt),
        .array => |a| {
            try out.append(arena, '[');
            for (a.items, 0..) |item, idx| {
                if (idx > 0) try out.append(arena, ',');
                try writeNodeJson(out, arena, item);
            }
            try out.append(arena, ']');
        },
        .table => |t| {
            var keys: std.ArrayList([]const u8) = .empty;
            var it = t.iterator();
            while (it.next()) |e| try keys.append(arena, e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            try out.append(arena, '{');
            for (keys.items, 0..) |k, idx| {
                if (idx > 0) try out.append(arena, ',');
                try eb.writeJsonString(out, arena, k);
                try out.append(arena, ':');
                try writeNodeJson(out, arena, t.get(k).?);
            }
            try out.append(arena, '}');
        },
    }
}

fn decodeToolSpec(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.ToolSpec {
    try checkUnknownKeys(arena, tbl, &schema.ToolSpec.fields, ctx, err_out);
    return .{
        .bin = try optString(arena, tbl, "bin", ctx, err_out),
        .min_version = try optString(arena, tbl, "min_version", ctx, err_out),
    };
}

fn decodeTools(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), err_out: *?[]u8) DecodeErr!schema.Tools {
    try checkUnknownKeys(arena, tbl, &schema.Tools.fields, "site.tools", err_out);
    return .{
        .eb_stack = if (try optTable(arena, tbl, "eb_stack", "site.tools", err_out)) |t| try decodeToolSpec(arena, t, "site.tools.eb_stack", err_out) else null,
        .eb_keep_logs = if (try optTable(arena, tbl, "eb_keep_logs", "site.tools", err_out)) |t| try decodeToolSpec(arena, t, "site.tools.eb_keep_logs", err_out) else null,
        .eb_staged_rebuild = if (try optTable(arena, tbl, "eb_staged_rebuild", "site.tools", err_out)) |t| try decodeToolSpec(arena, t, "site.tools.eb_staged_rebuild", err_out) else null,
        .eb_local = if (try optTable(arena, tbl, "eb_local", "site.tools", err_out)) |t| try decodeToolSpec(arena, t, "site.tools.eb_local", err_out) else null,
        .eb_where = if (try optTable(arena, tbl, "eb_where", "site.tools", err_out)) |t| try decodeToolSpec(arena, t, "site.tools.eb_where", err_out) else null,
    };
}

fn decodePhaseArgs(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.PhaseArgs {
    try checkUnknownKeys(arena, tbl, &schema.PhaseArgs.fields, ctx, err_out);
    return .{
        .plan = try optString(arena, tbl, "plan", ctx, err_out),
        .build = try optString(arena, tbl, "build", ctx, err_out),
        .short = try optString(arena, tbl, "short", ctx, err_out),
        .cpu = try optString(arena, tbl, "cpu", ctx, err_out),
        .cache = try optString(arena, tbl, "cache", ctx, err_out),
    };
}

fn decodeRoute(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.Route {
    try checkUnknownKeys(arena, tbl, &schema.Route.fields, ctx, err_out);
    return .{
        .kind = try optStringDefault(arena, tbl, "kind", "none", ctx, err_out),
        .command = try optString(arena, tbl, "command", ctx, err_out),
        .args = try optStringArrayDefault(arena, tbl, "args", &.{}, ctx, err_out),
        .env = try optStringMap(arena, tbl, "env", ctx, err_out),
        .runtime_root = try optString(arena, tbl, "runtime_root", ctx, err_out),
        .shares_ro = try optStringArrayDefault(arena, tbl, "shares_ro", &.{}, ctx, err_out),
        .shares_rw = try optStringArrayDefault(arena, tbl, "shares_rw", &.{}, ctx, err_out),
        .receipt_digest_env = try optString(arena, tbl, "receipt_digest_env", ctx, err_out),
        .phases = try optStringArrayDefault(arena, tbl, "phases", &schema.default_route_phases, ctx, err_out),
    };
}

fn decodeSelect(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.Select {
    try checkUnknownKeys(arena, tbl, &schema.Select.fields, ctx, err_out);
    return .{
        .option = try reqString(arena, tbl, "option", ctx, err_out),
        .value = try reqString(arena, tbl, "value", ctx, err_out),
        .aliases = try optStringArrayDefault(arena, tbl, "aliases", &.{}, ctx, err_out),
        .exclude_option = try optString(arena, tbl, "exclude_option", ctx, err_out),
        .separator = try optStringDefault(arena, tbl, "separator", ",", ctx, err_out),
        .when_absent = try optStringDefault(arena, tbl, "when_absent", "all", ctx, err_out),
        .strip = try optBoolDefault(arena, tbl, "strip", false, ctx, err_out),
    };
}

fn decodeHardware(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.Hardware {
    try checkUnknownKeys(arena, tbl, &schema.Hardware.fields, ctx, err_out);
    return .{
        .vendor_id = try optString(arena, tbl, "vendor_id", ctx, err_out),
        .cpu_family = try optU32(arena, tbl, "cpu_family", ctx, err_out),
        .model = try optU32(arena, tbl, "model", ctx, err_out),
    };
}

fn decodeBuildTypeOverride(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), ctx: []const u8, err_out: *?[]u8) DecodeErr!schema.BuildTypeOverride {
    try checkUnknownKeys(arena, tbl, &schema.BuildTypeOverride.fields, ctx, err_out);
    return .{
        .eb_optarch = try optString(arena, tbl, "eb_optarch", ctx, err_out),
        .max_parallel = try optU32(arena, tbl, "max_parallel", ctx, err_out),
    };
}

fn decodeTarget(arena: Allocator, tbl: *const std.StringArrayHashMapUnmanaged(Node), err_out: *?[]u8) DecodeErr!schema.Target {
    try checkUnknownKeys(arena, tbl, &schema.Target.fields, "targets[]", err_out);
    const name = try reqString(arena, tbl, "name", "targets[]", err_out);

    var fetch_json: ?[]const u8 = null;
    if (try optTable(arena, tbl, "fetch_profile", "targets[]", err_out)) |fp| {
        var jbuf: std.ArrayList(u8) = .empty;
        try writeNodeJson(&jbuf, arena, .{ .table = fp.* });
        fetch_json = try jbuf.toOwnedSlice(arena);
    }

    var bt_entries: std.ArrayList(schema.BuildTypeMap.Entry) = .empty;
    if (try optTable(arena, tbl, "build_types", "targets[]", err_out)) |bt_tbl| {
        var it = bt_tbl.iterator();
        while (it.next()) |e| {
            const sub = switch (e.value_ptr.*) {
                .table => |*t| t,
                else => return fail(arena, err_out, "targets[].build_types.{s}: expected table", .{e.key_ptr.*}),
            };
            const bctx = try std.fmt.allocPrint(arena, "targets[].build_types.{s}", .{e.key_ptr.*});
            try bt_entries.append(arena, .{
                .key = e.key_ptr.*,
                .value = try decodeBuildTypeOverride(arena, sub, bctx, err_out),
            });
        }
        std.mem.sort(schema.BuildTypeMap.Entry, bt_entries.items, {}, struct {
            fn lt(_: void, a: schema.BuildTypeMap.Entry, b: schema.BuildTypeMap.Entry) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.lt);
    }

    return .{
        .name = name,
        .build_lists = try optStringArrayDefault(arena, tbl, "build_lists", &.{}, "targets[]", err_out),
        .eb_optarch = try optString(arena, tbl, "eb_optarch", "targets[]", err_out),
        .max_parallel = try optU32(arena, tbl, "max_parallel", "targets[]", err_out),
        .cuda_compute_capabilities = try optString(arena, tbl, "cuda_compute_capabilities", "targets[]", err_out),
        .cpu_target = try optString(arena, tbl, "cpu_target", "targets[]", err_out),
        .accel_target = try optString(arena, tbl, "accel_target", "targets[]", err_out),
        .site_prefix = try optString(arena, tbl, "site_prefix", "targets[]", err_out),
        .software_root = try optString(arena, tbl, "software_root", "targets[]", err_out),
        .modules_root = try optString(arena, tbl, "modules_root", "targets[]", err_out),
        .staged = try optBool(arena, tbl, "staged", "targets[]", err_out),
        .ledger_config = try optString(arena, tbl, "ledger_config", "targets[]", err_out),
        .default = try optBoolDefault(arena, tbl, "default", false, "targets[]", err_out),
        .phases = if (try optTable(arena, tbl, "phases", "targets[]", err_out)) |t| try decodePhaseArgs(arena, t, "targets[].phases", err_out) else null,
        .route = if (try optTable(arena, tbl, "route", "targets[]", err_out)) |t| try decodeRoute(arena, t, "targets[].route", err_out) else null,
        .select = if (try optTable(arena, tbl, "select", "targets[]", err_out)) |t| try decodeSelect(arena, t, "targets[].select", err_out) else null,
        .hardware = if (try optTable(arena, tbl, "hardware", "targets[]", err_out)) |t| try decodeHardware(arena, t, "targets[].hardware", err_out) else null,
        .cpu_hardware = if (try optTable(arena, tbl, "cpu_hardware", "targets[]", err_out)) |t| try decodeHardware(arena, t, "targets[].cpu_hardware", err_out) else null,
        .fetch_profile_json = fetch_json,
        .package_env = try optNestedStringMap(arena, tbl, "package_env", "targets[]", err_out),
        .build_types = .{ .entries = try bt_entries.toOwnedSlice(arena) },
    };
}

fn decodeSite(arena: Allocator, root: *const std.StringArrayHashMapUnmanaged(Node), err_out: *?[]u8) DecodeErr!schema.Site {
    try checkUnknownKeys(arena, root, &schema.Site.fields, "", err_out);

    const schema_version = try reqU32(arena, root, "schema_version", "top level", err_out);
    const kind = try reqString(arena, root, "kind", "top level", err_out);

    // [site]
    const site_tbl = try reqTable(arena, root, "site", "top level", err_out);
    try checkUnknownKeys(arena, site_tbl, &schema.SiteInfo.fields, "site", err_out);
    const env_overrides: schema.EnvOverrides = blk: {
        const v = site_tbl.get("env_overrides") orelse break :blk schema.EnvOverrides.default_val;
        switch (v) {
            .string => |s| break :blk .{ .mode = s },
            .array => |a| {
                var ks: std.ArrayList([]const u8) = .empty;
                for (a.items) |item| {
                    switch (item) {
                        .string => |s| try ks.append(arena, s),
                        else => return fail(arena, err_out, "site.env_overrides: expected string or array of string", .{}),
                    }
                }
                break :blk .{ .keys = try ks.toOwnedSlice(arena) };
            },
            else => return fail(arena, err_out, "site.env_overrides: expected string or array of string", .{}),
        }
    };
    const site_info = schema.SiteInfo{
        .name = try reqString(arena, site_tbl, "name", "site", err_out),
        .project = try optString(arena, site_tbl, "project", "site", err_out),
        .build_account = try optString(arena, site_tbl, "build_account", "site", err_out),
        .default_group = try optString(arena, site_tbl, "default_group", "site", err_out),
        .stack_generation = try optString(arena, site_tbl, "stack_generation", "site", err_out),
        .env_overrides = env_overrides,
        .tools = if (try optTable(arena, site_tbl, "tools", "site", err_out)) |t| try decodeTools(arena, t, err_out) else null,
    };

    // [scheduler]
    const sched_tbl = try reqTable(arena, root, "scheduler", "top level", err_out);
    try checkUnknownKeys(arena, sched_tbl, &schema.Scheduler.fields, "scheduler", err_out);
    const scheduler = schema.Scheduler{
        .kind = try reqString(arena, sched_tbl, "kind", "scheduler", err_out),
        .launch = try optStringDefault(arena, sched_tbl, "launch", "", "scheduler", err_out),
        .common_args = try optStringArrayDefault(arena, sched_tbl, "common_args", &.{}, "scheduler", err_out),
        .env = try optStringMap(arena, sched_tbl, "env", "scheduler", err_out),
        .job_name_template = try optStringDefault(arena, sched_tbl, "job_name_template", "{project}-{build}-{phase}", "scheduler", err_out),
        .sbatch = try optString(arena, sched_tbl, "sbatch", "scheduler", err_out),
        .squeue = try optString(arena, sched_tbl, "squeue", "scheduler", err_out),
        .scancel = try optString(arena, sched_tbl, "scancel", "scheduler", err_out),
    };

    // [phase_defaults]
    const phase_defaults = if (try optTable(arena, root, "phase_defaults", "top level", err_out)) |t|
        try decodePhaseArgs(arena, t, "phase_defaults", err_out)
    else
        null;

    // [[targets]]
    const targets_node = root.getPtr("targets") orelse return fail(arena, err_out, "missing field `targets` in top level", .{});
    const targets_arr = switch (targets_node.*) {
        .array => |*a| a,
        else => return fail(arena, err_out, "targets: expected array of table", .{}),
    };
    var targets: std.ArrayList(schema.Target) = .empty;
    for (targets_arr.items) |*item| {
        const t = switch (item.*) {
            .table => |*tbl| tbl,
            else => return fail(arena, err_out, "targets[]: expected table", .{}),
        };
        try targets.append(arena, try decodeTarget(arena, t, err_out));
    }

    // [filesystems]
    const fs_tbl = try reqTable(arena, root, "filesystems", "top level", err_out);
    try checkUnknownKeys(arena, fs_tbl, &schema.Filesystems.fields, "filesystems", err_out);
    const filesystems = schema.Filesystems{
        .scratch = try reqString(arena, fs_tbl, "scratch", "filesystems", err_out),
        .tmp = try reqString(arena, fs_tbl, "tmp", "filesystems", err_out),
        .build_path = try reqString(arena, fs_tbl, "build_path", "filesystems", err_out),
        .job_dir = try optString(arena, fs_tbl, "job_dir", "filesystems", err_out),
        .source_paths = try optStringArrayDefault(arena, fs_tbl, "source_paths", &.{}, "filesystems", err_out),
        .install_root = try reqString(arena, fs_tbl, "install_root", "filesystems", err_out),
        .export_install_vars = try optStringDefault(arena, fs_tbl, "export_install_vars", "single", "filesystems", err_out),
        .log_root = try reqString(arena, fs_tbl, "log_root", "filesystems", err_out),
        .shard_dir = try optString(arena, fs_tbl, "shard_dir", "filesystems", err_out),
        .read_only_installdir = try optBoolDefault(arena, fs_tbl, "read_only_installdir", false, "filesystems", err_out),
        .read_only_installdir_value = try optStringDefault(arena, fs_tbl, "read_only_installdir_value", "1", "filesystems", err_out),
        .configs_repo = try optString(arena, fs_tbl, "configs_repo", "filesystems", err_out),
    };

    // [list]
    const list_policy: ?schema.ListPolicy = if (try optTable(arena, root, "list", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.ListPolicy.fields, "list", err_out);
        break :blk .{
            .allowed_options = try optStringArray(arena, t, "allowed_options", "list", err_out),
            .refuse_written = try optStringArrayDefault(arena, t, "refuse_written", &.{}, "list", err_out),
            .easyconfig_trees = try optStringArray(arena, t, "easyconfig_trees", "list", err_out),
            .require_module = try optBoolDefault(arena, t, "require_module", false, "list", err_out),
        };
    } else null;

    // [admission]
    const admission: ?schema.Admission = if (try optTable(arena, root, "admission", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Admission.fields, "admission", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "admission", err_out),
            .required = try optBoolDefault(arena, t, "required", false, "admission", err_out),
            .quota_gpfs = try optString(arena, t, "quota_gpfs", "admission", err_out),
            .quota_user = try optString(arena, t, "quota_user", "admission", err_out),
            .mmlsquota = try optString(arena, t, "mmlsquota", "admission", err_out),
            .quota_json = try optString(arena, t, "quota_json", "admission", err_out),
            .live_jobs_user = try optString(arena, t, "live_jobs_user", "admission", err_out),
            .live_jobs_skip = try optStringArrayDefault(arena, t, "live_jobs_skip", &.{}, "admission", err_out),
            .quota_cmd = try optString(arena, t, "quota_cmd", "admission", err_out),
            .live_jobs_cmd = try optString(arena, t, "live_jobs_cmd", "admission", err_out),
            .lock = try optString(arena, t, "lock", "admission", err_out),
            .lock_kind = try optStringDefault(arena, t, "lock_kind", "flock", "admission", err_out),
            .reservations = try optString(arena, t, "reservations", "admission", err_out),
            .margin = try optU64(arena, t, "margin", "admission", err_out),
            .unknown_reserve = try optU64(arena, t, "unknown_reserve", "admission", err_out),
            .default_footprint = try optU64(arena, t, "default_footprint", "admission", err_out),
            .job_id_env = try optStringDefault(arena, t, "job_id_env", "SLURM_JOB_ID", "admission", err_out),
            .quota_total = try optU64(arena, t, "quota_total", "admission", err_out),
            .footprints = try optString(arena, t, "footprints", "admission", err_out),
            .line_overhead = try optU64(arena, t, "line_overhead", "admission", err_out),
            .attempts = try optU32Default(arena, t, "attempts", 5, "admission", err_out),
            .wait_seconds = try optU64Default(arena, t, "wait_seconds", 60, "admission", err_out),
            .max_wait_seconds = try optU64Default(arena, t, "max_wait_seconds", 600, "admission", err_out),
            .anchor = try optStringArrayDefault(arena, t, "anchor", &.{}, "admission", err_out),
            .anchor_wait_seconds = try optU64Default(arena, t, "anchor_wait_seconds", 3600, "admission", err_out),
        };
    } else null;

    // [shards]
    const shards: ?schema.Shards = if (try optTable(arena, root, "shards", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Shards.fields, "shards", err_out);
        const pb_str = try optStringDefault(arena, t, "prelude_batching", "waves", "shards", err_out);
        const pb = schema.PreludeBatching.parse(pb_str) orelse
            return fail(arena, err_out, "shards.prelude_batching: unknown variant `{s}`, expected one of `waves`, `unit`, `line`", .{pb_str});
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "shards", err_out),
            .count = try optU32Default(arena, t, "count", 1, "shards", err_out),
            .planner_exit_unsharded = try optI32Default(arena, t, "planner_exit_unsharded", 3, "shards", err_out),
            .lift_cpu_prerequisites = try optBoolDefault(arena, t, "lift_cpu_prerequisites", false, "shards", err_out),
            .easyconfigs = try optStringArrayDefault(arena, t, "easyconfigs", &.{}, "shards", err_out),
            .weights = try optString(arena, t, "weights", "shards", err_out),
            .installed_modules_dirs = try optStringArrayDefault(arena, t, "installed_modules_dirs", &.{}, "shards", err_out),
            .installed_modules_dirs_from_env = try optStringArrayDefault(arena, t, "installed_modules_dirs_from_env", &.{}, "shards", err_out),
            .easyconfigs_from_env = try optStringArrayDefault(arena, t, "easyconfigs_from_env", &.{}, "shards", err_out),
            .easyconfigs_repo = try optString(arena, t, "easyconfigs_repo", "shards", err_out),
            .build_robot_paths_from_env = try optStringArrayDefault(arena, t, "build_robot_paths_from_env", &.{}, "shards", err_out),
            .easyconfigs_url = try optString(arena, t, "easyconfigs_url", "shards", err_out),
            .easyconfigs_fallback_urls = try optStringArrayDefault(arena, t, "easyconfigs_fallback_urls", &.{}, "shards", err_out),
            .easyconfigs_branch = try optStringDefault(arena, t, "easyconfigs_branch", "develop", "shards", err_out),
            .git = try optString(arena, t, "git", "shards", err_out),
            .planning_module_dirs = try optStringArrayDefault(arena, t, "planning_module_dirs", &.{}, "shards", err_out),
            .planning_modulepath_match = try optStringArrayDefault(arena, t, "planning_modulepath_match", &.{}, "shards", err_out),
            .planning_robot_paths = try optBoolDefault(arena, t, "planning_robot_paths", false, "shards", err_out),
            .prelude_batching = pb,
            .prelude_max_batch = try optU32Default(arena, t, "prelude_max_batch", 0, "shards", err_out),
            .prelude_concurrency = try optU32Default(arena, t, "prelude_concurrency", 1, "shards", err_out),
        };
    } else null;

    // [resume]
    const resume_cfg: ?schema.Resume = if (try optTable(arena, root, "resume", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Resume.fields, "resume", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", false, "resume", err_out),
            .easyconfigs = try optStringArrayDefault(arena, t, "easyconfigs", &.{}, "resume", err_out),
            .shards = try optU32Default(arena, t, "shards", 1, "resume", err_out),
        };
    } else null;

    // [attest]
    const attest: ?schema.Attest = if (try optTable(arena, root, "attest", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Attest.fields, "attest", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", false, "attest", err_out),
            .log_dir = try optString(arena, t, "log_dir", "attest", err_out),
            .key = try optString(arena, t, "key", "attest", err_out),
            .origin = try optString(arena, t, "origin", "attest", err_out),
            .trusted = try optStringArrayDefault(arena, t, "trusted", &.{}, "attest", err_out),
            .bin = try optStringDefault(arena, t, "bin", "rfc9162-sidecar", "attest", err_out),
            .image_digest_env = try optString(arena, t, "image_digest_env", "attest", err_out),
            .easyconfigs = try optStringArrayDefault(arena, t, "easyconfigs", &.{}, "attest", err_out),
            .easyblocks = try optStringArrayDefault(arena, t, "easyblocks", &.{}, "attest", err_out),
            .patches = try optStringArrayDefault(arena, t, "patches", &.{}, "attest", err_out),
        };
    } else null;

    // [sources]
    const sources: ?schema.Sources = if (try optTable(arena, root, "sources", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Sources.fields, "sources", err_out);
        const cache: ?schema.SourceCache = if (try optTable(arena, t, "cache", "sources", err_out)) |c| cache_blk: {
            const key = "sources.cache";
            const row = "sources.cache.files[]";
            try checkUnknownKeys(arena, c, &schema.SourceCache.fields, key, err_out);
            var files: std.ArrayList(schema.CacheFile) = .empty;
            if (c.getPtr("files")) |node| {
                if (node.* != .array) return fail(arena, err_out, "sources.cache.files: expected array of table", .{});
                for (node.array.items) |*item| {
                    if (item.* != .table) return fail(arena, err_out, "sources.cache.files[]: expected table", .{});
                    const f = &item.table;
                    try checkUnknownKeys(arena, f, &schema.CacheFile.fields, row, err_out);
                    try files.append(arena, .{
                        .recipe = try reqString(arena, f, "recipe", row, err_out),
                        .name = try reqString(arena, f, "name", row, err_out),
                        .bytes = try reqU64(arena, f, "bytes", row, err_out),
                        .sha256 = try reqString(arena, f, "sha256", row, err_out),
                    });
                }
            }
            break :cache_blk .{
                .root = try reqString(arena, c, "root", key, err_out),
                .tree = try reqString(arena, c, "tree", key, err_out),
                .mode = try optStringDefault(arena, c, "mode", "read-only", key, err_out),
                .publish_for = try optStringArrayDefault(arena, c, "publish_for", schema.SourceCache.default_publishers, key, err_out),
                .files = try files.toOwnedSlice(arena),
            };
        } else null;
        var assets: std.ArrayList(schema.OfflineAsset) = .empty;
        if (t.getPtr("assets")) |an| {
            const arr = switch (an.*) {
                .array => |*a| a,
                else => return fail(arena, err_out, "sources.assets: expected array of table", .{}),
            };
            for (arr.items) |*item| {
                const at = switch (item.*) {
                    .table => |*tbl| tbl,
                    else => return fail(arena, err_out, "sources.assets[]: expected table", .{}),
                };
                try checkUnknownKeys(arena, at, &schema.OfflineAsset.fields, "sources.assets[]", err_out);
                try assets.append(arena, .{
                    .path = try reqString(arena, at, "path", "sources.assets[]", err_out),
                    .url = try reqString(arena, at, "url", "sources.assets[]", err_out),
                    .sha256 = try reqString(arena, at, "sha256", "sources.assets[]", err_out),
                    .consumer = try reqString(arena, at, "consumer", "sources.assets[]", err_out),
                    .local_name = try optString(arena, at, "local_name", "sources.assets[]", err_out),
                });
            }
        }
        var foreign: std.ArrayList(schema.ForeignInput) = .empty;
        if (t.getPtr("foreign")) |fn_node| {
            const arr = switch (fn_node.*) {
                .array => |*a| a,
                else => return fail(arena, err_out, "sources.foreign: expected array of table", .{}),
            };
            for (arr.items) |*item| {
                const ft = switch (item.*) {
                    .table => |*tbl| tbl,
                    else => return fail(arena, err_out, "sources.foreign[]: expected table", .{}),
                };
                try checkUnknownKeys(arena, ft, &schema.ForeignInput.fields, "sources.foreign[]", err_out);
                try foreign.append(arena, .{
                    .source = try reqString(arena, ft, "source", "sources.foreign[]", err_out),
                    .format = try reqString(arena, ft, "format", "sources.foreign[]", err_out),
                    .toolchain = try reqString(arena, ft, "toolchain", "sources.foreign[]", err_out),
                });
            }
        }
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "sources", err_out),
            .prefetch = try optBoolDefault(arena, t, "prefetch", true, "sources", err_out),
            .cache = cache,
            .extra_args = try optStringArrayDefault(arena, t, "extra_args", &.{}, "sources", err_out),
            .alloc = try optString(arena, t, "alloc", "sources", err_out),
            .easyconfigs = try optStringArrayDefault(arena, t, "easyconfigs", &.{}, "sources", err_out),
            .assets = try assets.toOwnedSlice(arena),
            .foreign = try foreign.toOwnedSlice(arena),
            .offline_wrapper = try optStringArrayDefault(arena, t, "offline_wrapper", &.{}, "sources", err_out),
        };
    } else null;

    // [modules]
    const modules: schema.Modules = if (try optTable(arena, root, "modules", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Modules.fields, "modules", err_out);
        const eessi: ?schema.Eessi = if (try optTable(arena, t, "eessi", "modules", err_out)) |et| eblk: {
            try checkUnknownKeys(arena, et, &schema.Eessi.fields, "modules.eessi", err_out);
            break :eblk .{
                .enabled = try optBoolDefault(arena, et, "enabled", true, "modules.eessi", err_out),
                .site_install = try optBoolDefault(arena, et, "site_install", false, "modules.eessi", err_out),
                .bootstrap_modulepath = try optString(arena, et, "bootstrap_modulepath", "modules.eessi", err_out),
                .cpu_override_var = try optStringDefault(arena, et, "cpu_override_var", "EESSI_SOFTWARE_SUBDIR_OVERRIDE", "modules.eessi", err_out),
                .accel_override_var = try optStringDefault(arena, et, "accel_override_var", "EESSI_ACCELERATOR_TARGET_OVERRIDE", "modules.eessi", err_out),
                .hooks_chain = try optString(arena, et, "hooks_chain", "modules.eessi", err_out),
                .accel_match = try optString(arena, et, "accel_match", "modules.eessi", err_out),
            };
        } else null;
        var env_list: std.ArrayList(schema.ModuleEnv) = .empty;
        if (t.getPtr("env")) |en| {
            const arr = switch (en.*) {
                .array => |*a| a,
                else => return fail(arena, err_out, "modules.env: expected array of table", .{}),
            };
            for (arr.items) |*item| {
                const et = switch (item.*) {
                    .table => |*tbl| tbl,
                    else => return fail(arena, err_out, "modules.env[]: expected table", .{}),
                };
                try env_list.append(arena, try decodeModuleEnv(arena, et, err_out));
            }
        }
        break :blk .{
            .init = try optStringArrayDefault(arena, t, "init", &.{}, "modules", err_out),
            .unuse_path = try optBoolDefault(arena, t, "unuse_path", false, "modules", err_out),
            .lmod_cmd = try optString(arena, t, "lmod_cmd", "modules", err_out),
            .shell = try optString(arena, t, "shell", "modules", err_out),
            .shell_init = try optString(arena, t, "shell_init", "modules", err_out),
            .eessi = eessi,
            .package_env = try optNestedStringMap(arena, t, "package_env", "modules", err_out),
            .env = try env_list.toOwnedSlice(arena),
        };
    } else .{};

    // [caches]
    const caches: ?schema.Caches = if (try optTable(arena, root, "caches", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Caches.fields, "caches", err_out);
        var ct_list: std.ArrayList(schema.CacheTarget) = .empty;
        if (t.getPtr("targets")) |ctn| {
            const arr = switch (ctn.*) {
                .array => |*a| a,
                else => return fail(arena, err_out, "caches.targets: expected array of table", .{}),
            };
            for (arr.items) |*item| {
                const ct = switch (item.*) {
                    .table => |*tbl| tbl,
                    else => return fail(arena, err_out, "caches.targets[]: expected table", .{}),
                };
                try checkUnknownKeys(arena, ct, &schema.CacheTarget.fields, "caches.targets[]", err_out);
                try ct_list.append(arena, .{
                    .target = try reqString(arena, ct, "target", "caches.targets[]", err_out),
                    .config = try reqString(arena, ct, "config", "caches.targets[]", err_out),
                    .config_sha256 = try optString(arena, ct, "config_sha256", "caches.targets[]", err_out),
                    .alloc = try optString(arena, ct, "alloc", "caches.targets[]", err_out),
                    .init_module = try optString(arena, ct, "init_module", "caches.targets[]", err_out),
                    .keep_env = try optStringArrayDefault(arena, ct, "keep_env", &.{}, "caches.targets[]", err_out),
                });
            }
        }
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "caches", err_out),
            .command = try optString(arena, t, "command", "caches", err_out),
            .finalize = try optStringArrayDefault(arena, t, "finalize", &.{}, "caches", err_out),
            .bindings = try optString(arena, t, "bindings", "caches", err_out),
            .bindings_sha256 = try optString(arena, t, "bindings_sha256", "caches", err_out),
            .init_module = try optString(arena, t, "init_module", "caches", err_out),
            .modules = try optStringArrayDefault(arena, t, "modules", &.{}, "caches", err_out),
            .targets = try ct_list.toOwnedSlice(arena),
        };
    } else null;

    // [checks]
    const checks: ?schema.Checks = if (try optTable(arena, root, "checks", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Checks.fields, "checks", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "checks", err_out),
            .command = try optString(arena, t, "command", "checks", err_out),
            .when = try optStringDefault(arena, t, "when", "clean", "checks", err_out),
        };
    } else null;

    // [logs]
    const logs: ?schema.Logs = if (try optTable(arena, root, "logs", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Logs.fields, "logs", err_out);
        const rotate: ?schema.Rotate = if (try optTable(arena, t, "rotate", "logs", err_out)) |rt| rblk: {
            try checkUnknownKeys(arena, rt, &schema.Rotate.fields, "logs.rotate", err_out);
            break :rblk .{
                .compress_after_days = try reqU32(arena, rt, "compress_after_days", "logs.rotate", err_out),
                .delete_after_days = try optU32(arena, rt, "delete_after_days", "logs.rotate", err_out),
            };
        } else null;
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "logs", err_out),
            .keep_failed = try optBoolDefault(arena, t, "keep_failed", true, "logs", err_out),
            .rotate = rotate,
        };
    } else null;

    // [rebuild]
    const rebuild: ?schema.Rebuild = if (try optTable(arena, root, "rebuild", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Rebuild.fields, "rebuild", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "rebuild", err_out),
            .staged = try optBoolDefault(arena, t, "staged", true, "rebuild", err_out),
            .state_root = try optString(arena, t, "state_root", "rebuild", err_out),
            .lock_timeout = try optU64Default(arena, t, "lock_timeout", 600, "rebuild", err_out),
            .backend = try optStringDefault(arena, t, "backend", "auto", "rebuild", err_out),
            .grace_hours = try optU32(arena, t, "grace_hours", "rebuild", err_out),
            .prepare = try optString(arena, t, "prepare", "rebuild", err_out),
            .ledger_config = try optString(arena, t, "ledger_config", "rebuild", err_out),
        };
    } else null;

    // [licences]
    const licences: ?schema.Licences = if (try optTable(arena, root, "licences", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Licences.fields, "licences", err_out);
        const req: ?schema.LicenceRequired = if (try optTable(arena, t, "required", "licences", err_out)) |rt| rblk: {
            try checkUnknownKeys(arena, rt, &schema.LicenceRequired.fields, "licences.required", err_out);
            break :rblk .{
                .software = try optStringArrayDefault(arena, rt, "software", &.{}, "licences.required", err_out),
            };
        } else null;
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "licences", err_out),
            .enforce = try optBoolDefault(arena, t, "enforce", true, "licences", err_out),
            .groups = try optStringMap(arena, t, "groups", "licences", err_out),
            .below_version = try optStringMap(arena, t, "below_version", "licences", err_out),
            .required = req,
            .exempt = try optStringArrayDefault(arena, t, "exempt", &.{}, "licences", err_out),
            .evidence = try optStringMap(arena, t, "evidence", "licences", err_out),
            .audit_roots = try optStringArrayDefault(arena, t, "audit_roots", &.{}, "licences", err_out),
            .env = try optNestedStringMap(arena, t, "env", "licences", err_out),
            .gids = try optU32Map(arena, t, "gids", "licences", err_out),
            .apply = try optString(arena, t, "apply", "licences", err_out),
        };
    } else null;

    // [notify]
    const notify: ?schema.Notify = if (try optTable(arena, root, "notify", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Notify.fields, "notify", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "notify", err_out),
            .webhook = try optString(arena, t, "webhook", "notify", err_out),
            .webhook_env = try optString(arena, t, "webhook_env", "notify", err_out),
            .when = try optStringDefault(arena, t, "when", "always", "notify", err_out),
            .timeout_seconds = try optU64Default(arena, t, "timeout_seconds", 10, "notify", err_out),
            .curl = try optStringDefault(arena, t, "curl", "curl", "notify", err_out),
        };
    } else null;

    // [sbom]
    const sbom: ?schema.Sbom = if (try optTable(arena, root, "sbom", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Sbom.fields, "sbom", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "sbom", err_out),
            .lock = try optString(arena, t, "lock", "sbom", err_out),
        };
    } else null;

    // [watch]
    const watch: ?schema.Watch = if (try optTable(arena, root, "watch", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Watch.fields, "watch", err_out);
        const abi_drift: ?schema.AbiDrift = if (try optTable(arena, t, "abi_drift", "watch", err_out)) |at| ablk: {
            try checkUnknownKeys(arena, at, &schema.AbiDrift.fields, "watch.abi_drift", err_out);
            break :ablk .{
                .enabled = try optBoolDefault(arena, at, "enabled", false, "watch.abi_drift", err_out),
                .probe = try optProbeMap(arena, at, "probe", "watch.abi_drift", err_out),
                .providers = try optStringListMap(arena, at, "providers", "watch.abi_drift", err_out),
            };
        } else null;
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", true, "watch", err_out),
            .state_dir = try optString(arena, t, "state_dir", "watch", err_out),
            .repository = try optString(arena, t, "repository", "watch", err_out),
            .modules_dirs = try optStringArrayDefault(arena, t, "modules_dirs", &.{}, "watch", err_out),
            .easyconfigs = try optStringArrayDefault(arena, t, "easyconfigs", &.{}, "watch", err_out),
            .rebuild_review = try optBoolDefault(arena, t, "rebuild_review", true, "watch", err_out),
            .abi_drift = abi_drift,
        };
    } else null;

    // [closure]
    const closure: ?schema.Closure = if (try optTable(arena, root, "closure", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Closure.fields, "closure", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", false, "closure", err_out),
            .format = try optStringDefault(arena, t, "format", "tar.zst", "closure", err_out),
            .sign_key = try optString(arena, t, "sign_key", "closure", err_out),
            .allowed_signers = try optString(arena, t, "allowed_signers", "closure", err_out),
            .ledger_log = try optString(arena, t, "ledger_log", "closure", err_out),
            .ledger_key = try optString(arena, t, "ledger_key", "closure", err_out),
            .ledger_head = try optString(arena, t, "ledger_head", "closure", err_out),
            .ledger_pubkey = try optString(arena, t, "ledger_pubkey", "closure", err_out),
            .stack = try optString(arena, t, "stack", "closure", err_out),
            .actor = try optString(arena, t, "actor", "closure", err_out),
        };
    } else null;

    const easyblocks_pins: ?schema.EasyblocksPins = if (try optTable(arena, root, "easyblocks_pins", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.EasyblocksPins.fields, "easyblocks_pins", err_out);
        break :blk .{
            .cache = try reqString(arena, t, "cache", "easyblocks_pins", err_out),
            .url = try reqString(arena, t, "url", "easyblocks_pins", err_out),
            .git = try reqString(arena, t, "git", "easyblocks_pins", err_out),
            .timeout_seconds = try optU64Default(arena, t, "timeout_seconds", 120, "easyblocks_pins", err_out),
        };
    } else null;

    const environment: ?schema.EnvironmentPolicy = if (try optTable(arena, root, "environment", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.EnvironmentPolicy.fields, "environment", err_out);
        break :blk .{
            .refuse = try optStringArrayDefault(arena, t, "refuse", &.{}, "environment", err_out),
            .drop = try optStringArrayDefault(arena, t, "drop", &.{}, "environment", err_out),
            .keep = try optStringArrayDefault(arena, t, "keep", &.{}, "environment", err_out),
            .set = try optStringMap(arena, t, "set", "environment", err_out),
        };
    } else null;

    const build_wrappers = try optStringListMap(arena, root, "build_wrappers", "top level", err_out);

    const install: ?schema.Install = if (try optTable(arena, root, "install", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Install.fields, "install", err_out);
        var tools: std.ArrayList(schema.InstallTool) = .empty;
        if (t.getPtr("tools")) |tn| {
            const arr = switch (tn.*) {
                .array => |*a| a,
                else => return fail(arena, err_out, "install.tools: expected array of table", .{}),
            };
            for (arr.items) |*item| {
                const tt = switch (item.*) {
                    .table => |*tbl| tbl,
                    else => return fail(arena, err_out, "install.tools[]: expected table", .{}),
                };
                try checkUnknownKeys(arena, tt, &schema.InstallTool.fields, "install.tools[]", err_out);
                try tools.append(arena, .{
                    .name = try reqString(arena, tt, "name", "install.tools[]", err_out),
                    .version = try reqString(arena, tt, "version", "install.tools[]", err_out),
                    .url = try reqString(arena, tt, "url", "install.tools[]", err_out),
                    .sha256 = try reqString(arena, tt, "sha256", "install.tools[]", err_out),
                    .member = try optString(arena, tt, "member", "install.tools[]", err_out),
                    .program_sha256 = try optString(arena, tt, "program_sha256", "install.tools[]", err_out),
                });
            }
        }
        break :blk .{
            .root = try reqString(arena, t, "root", "install", err_out),
            .proxy = try optString(arena, t, "proxy", "install", err_out),
            .asset_dir = try optString(arena, t, "asset_dir", "install", err_out),
            .timeout_seconds = try optU64Default(arena, t, "timeout_seconds", 600, "install", err_out),
            .tools = try tools.toOwnedSlice(arena),
        };
    } else null;

    var built_sources: std.ArrayList(schema.BuiltSource) = .empty;
    if (root.getPtr("built_sources")) |bn| {
        const arr = switch (bn.*) {
            .array => |*a| a,
            else => return fail(arena, err_out, "built_sources: expected array of table", .{}),
        };
        for (arr.items) |*item| {
            const bt = switch (item.*) {
                .table => |*tbl| tbl,
                else => return fail(arena, err_out, "built_sources[]: expected table", .{}),
            };
            try checkUnknownKeys(arena, bt, &schema.BuiltSource.fields, "built_sources[]", err_out);
            try built_sources.append(arena, .{
                .tree = try reqString(arena, bt, "tree", "built_sources[]", err_out),
                .tarball = try reqString(arena, bt, "tarball", "built_sources[]", err_out),
                .top = try reqString(arena, bt, "top", "built_sources[]", err_out),
                .mtime = try reqU64(arena, bt, "mtime", "built_sources[]", err_out),
                .recipes = try reqString(arena, bt, "recipes", "built_sources[]", err_out),
                .git = try reqString(arena, bt, "git", "built_sources[]", err_out),
            });
        }
    }

    var build_type_entries: std.ArrayList(schema.SiteBuildTypeMap.Entry) = .empty;
    if (try optTable(arena, root, "build_types", "top level", err_out)) |bt_tbl| {
        var it = bt_tbl.iterator();
        while (it.next()) |e| {
            const sub = switch (e.value_ptr.*) {
                .table => |*t| t,
                else => return fail(arena, err_out, "build_types.{s}: expected table", .{e.key_ptr.*}),
            };
            try build_type_entries.append(arena, .{
                .key = e.key_ptr.*,
                .value = try decodeSiteBuildType(arena, sub, e.key_ptr.*, err_out),
            });
        }
        std.mem.sort(schema.SiteBuildTypeMap.Entry, build_type_entries.items, {}, struct {
            fn lt(_: void, a: schema.SiteBuildTypeMap.Entry, b: schema.SiteBuildTypeMap.Entry) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.lt);
    }

    // [inventory]
    const inventory: ?schema.Inventory = if (try optTable(arena, root, "inventory", "top level", err_out)) |t| blk: {
        try checkUnknownKeys(arena, t, &schema.Inventory.fields, "inventory", err_out);
        break :blk .{
            .enabled = try optBoolDefault(arena, t, "enabled", false, "inventory", err_out),
            .out_dir = try optString(arena, t, "out_dir", "inventory", err_out),
            .modules_dir = try optString(arena, t, "modules_dir", "inventory", err_out),
            .key = try optString(arena, t, "key", "inventory", err_out),
            .scope = try optString(arena, t, "scope", "inventory", err_out),
            .shard = try optString(arena, t, "shard", "inventory", err_out),
        };
    } else null;

    return .{
        .schema_version = schema_version,
        .kind = kind,
        .site = site_info,
        .scheduler = scheduler,
        .phase_defaults = phase_defaults,
        .targets = try targets.toOwnedSlice(arena),
        .filesystems = filesystems,
        .list = list_policy,
        .admission = admission,
        .shards = shards,
        .resume_cfg = resume_cfg,
        .attest = attest,
        .sources = sources,
        .modules = modules,
        .caches = caches,
        .checks = checks,
        .logs = logs,
        .rebuild = rebuild,
        .licences = licences,
        .easyblocks_pins = easyblocks_pins,
        .environment = environment,
        .notify = notify,
        .sbom = sbom,
        .watch = watch,
        .closure = closure,
        .build_wrappers = build_wrappers,
        .install = install,
        .built_sources = try built_sources.toOwnedSlice(arena),
        .build_types = .{ .entries = try build_type_entries.toOwnedSlice(arena) },
        .inventory = inventory,
    };
}

// ---------- Semantic Validation ----------

const placeholders_job_name = [_][]const u8{ "project", "build", "phase", "target" };
const placeholders_per_target = [_][]const u8{"target"};
const placeholders_sources = [_][]const u8{ "target", "run_id" };
const placeholders_build_path = [_][]const u8{ "target", "job_dir" };
const placeholders_per_job = [_][]const u8{ "job", "user" };
const placeholders_route_all = [_][]const u8{ "phase_dir", "log_dir", "work_dir", "target", "phase", "runtime_root", "shares_ro", "shares_rw" };
const placeholders_route_basic = [_][]const u8{ "phase_dir", "log_dir", "work_dir", "target", "phase" };

pub fn nameOk(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn envNameOk(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

pub fn checkWebhookUrl(url: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return "must start with http:// or https://";

    for (url) |c| {
        if (std.ascii.isWhitespace(c) or std.ascii.isControl(c) or c == '"' or c == '\\' or c == '$' or c == '`' or c == '!') {
            return "must not hold a space, a quote, a backslash, a shell expansion, or a control character";
        }
    }
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const raw_auth = rest[0..auth_end];
    const authority = if (std.mem.lastIndexOfScalar(u8, raw_auth, '@')) |at| raw_auth[at + 1 ..] else raw_auth;
    if (!std.mem.startsWith(u8, authority, "[")) {
        var colons: usize = 0;
        for (authority) |c| if (c == ':') {
            colons += 1;
        };
        if (colons > 1) return "an IPv6 address must be enclosed in brackets";
    }
    const host_name = if (std.mem.startsWith(u8, authority, "[")) blk: {
        const close = std.mem.indexOfScalar(u8, authority[1..], ']') orelse break :blk "";
        break :blk authority[1 .. 1 + close];
    } else if (std.mem.indexOfScalar(u8, authority, ':')) |col|
        authority[0..col]
    else
        authority;
    if (host_name.len == 0) return "names no host";
    return null;
}

fn validateEnvMap(gpa: Allocator, path: []const u8, values: schema.StringMap, errs: *std.ArrayList([]u8)) Allocator.Error!void {
    for (values.entries) |e| {
        if (!envNameOk(e.key)) {
            try errs.append(gpa, try std.fmt.allocPrint(gpa, "{s}: `{s}` is not an environment variable name", .{ path, e.key }));
        }
    }
}

fn checkPlaceholders(gpa: Allocator, key: []const u8, text: []const u8, allowed: []const []const u8, errs: *std.ArrayList([]u8)) Allocator.Error!void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '{')) |i| {
        if (std.mem.indexOfScalar(u8, rest[i..], '}')) |j| {
            const pname = rest[i + 1 .. i + j];
            var ok = false;
            for (allowed) |a| {
                if (std.mem.eql(u8, a, pname)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) {
                var known: std.ArrayList(u8) = .empty;
                defer known.deinit(gpa);
                for (allowed, 0..) |a, idx| {
                    if (idx > 0) try known.appendSlice(gpa, ", ");
                    try known.print(gpa, "{{{s}}}", .{a});
                }
                try errs.append(gpa, try std.fmt.allocPrint(gpa, "{s}: unknown placeholder {{{s}}}; known: {s}", .{ key, pname, known.items }));
            }
            rest = rest[i + j + 1 ..];
        } else {
            try errs.append(gpa, try std.fmt.allocPrint(gpa, "{s}: unbalanced `{{`", .{key}));
            break;
        }
    }
}

pub fn resumeEasyconfigTrees(s: *const schema.Site) []const []const u8 {
    if (s.resume_cfg) |r| {
        if (r.enabled and r.easyconfigs.len > 0) return r.easyconfigs;
    }
    if (s.shards) |sh| return sh.easyconfigs;
    return &.{};
}

pub fn attestEasyconfigTrees(s: *const schema.Site) []const []const u8 {
    if (s.attest) |a| {
        if (a.enabled and a.easyconfigs.len > 0) return a.easyconfigs;
    }
    return resumeEasyconfigTrees(s);
}

fn hasWhitespace(s: []const u8) bool {
    for (s) |c| if (std.ascii.isWhitespace(c)) return true;
    return false;
}

fn validateAttest(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const a = s.attestOn() orelse return;
    if (a.log_dir) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest.log_dir: `{s}` is not an absolute path", .{p}));
    } else {
        try e.append(gpa, try gpa.dupe(u8, "attest.log_dir: required when [attest] is enabled"));
    }
    if (a.key) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest.key: `{s}` is not an absolute path", .{p}));
    } else {
        try e.append(gpa, try gpa.dupe(u8, "attest.key: required when [attest] is enabled"));
    }
    const origin_ok = if (a.origin) |o| o.len > 0 and !hasWhitespace(o) else false;
    if (!origin_ok) {
        try e.append(gpa, try gpa.dupe(u8, "attest.origin: required when [attest] is enabled, with no whitespace"));
    }
    if (a.trusted.len == 0) {
        try e.append(gpa, try gpa.dupe(u8, "attest.trusted: at least one verifier line is required when [attest] is enabled"));
    }
    for (a.trusted) |line| {
        var pluses: usize = 0;
        for (line) |c| if (c == '+') {
            pluses += 1;
        };
        if (line.len == 0 or pluses < 2) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "attest.trusted: `{s}` is not name+keyid+base64", .{line}));
        }
    }
    if (a.bin.len == 0) try e.append(gpa, try gpa.dupe(u8, "attest.bin: must not be empty"));
    if (a.image_digest_env) |n| {
        if (!envNameOk(n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest.image_digest_env: `{s}` is not an environment variable name", .{n}));
    }
    const trees = attestEasyconfigTrees(s);
    if (trees.len == 0) {
        try e.append(gpa, try gpa.dupe(u8, "[attest] enabled needs easyconfigs, on attest.easyconfigs, resume.easyconfigs or shards.easyconfigs"));
    }
    for (trees) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest path: `{s}` is not an absolute path", .{p}));
    }
    for (a.easyblocks) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest path: `{s}` is not an absolute path", .{p}));
    }
    for (a.patches) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "attest path: `{s}` is not an absolute path", .{p}));
    }
}

fn validateResume(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (s.resumeOn() == null) return;
    const trees = resumeEasyconfigTrees(s);
    if (trees.len == 0) {
        try e.append(gpa, try gpa.dupe(u8, "[resume] enabled needs easyconfigs, on resume.easyconfigs or shards.easyconfigs"));
    }
    for (trees) |p| {
        if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "resume easyconfigs: `{s}` is not an absolute path", .{p}));
    }
    if (s.filesystems.job_dir == null) return;
    if (s.filesystems.configs_repo) |p| {
        if (!std.mem.startsWith(u8, p, "/")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.configs_repo: `{s}` is not an absolute path, which [resume] needs to name the requeued workspace", .{p}));
        }
    } else {
        try e.append(gpa, try gpa.dupe(u8, "filesystems.configs_repo: required when [resume] is enabled and filesystems.job_dir is set"));
    }
}

fn containsUnresolvedJobDir(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "{job_dir}") != null or
        std.mem.indexOf(u8, s, "{work_dir}") != null or
        std.mem.indexOf(u8, s, "{job}") != null or
        std.mem.indexOf(u8, s, "{user}") != null;
}

fn expandRouteText(gpa: Allocator, text: []const u8, work: []const u8, target: []const u8, root: []const u8, ro: []const u8, rw: []const u8) Allocator.Error![]u8 {
    const a = try native_exec.replaceAll(gpa, text, "{work_dir}", work);
    defer gpa.free(a);
    const b = try native_exec.replaceAll(gpa, a, "{target}", target);
    defer gpa.free(b);
    const c = try native_exec.replaceAll(gpa, b, "{runtime_root}", root);
    defer gpa.free(c);
    const d = try native_exec.replaceAll(gpa, c, "{shares_ro}", ro);
    defer gpa.free(d);
    return native_exec.replaceAll(gpa, d, "{shares_rw}", rw);
}

fn routeNamesUnresolvedJobDir(gpa: Allocator, target_name: []const u8, build_path: []const u8, r: *const schema.Route) Allocator.Error!bool {
    const work = try native_exec.replaceAll(gpa, build_path, "{target}", target_name);
    defer gpa.free(work);
    const root_in = r.runtime_root orelse "";
    const root = try expandRouteText(gpa, root_in, work, target_name, "", "", "");
    defer gpa.free(root);
    if (containsUnresolvedJobDir(root)) return true;
    if (r.command) |cmd| {
        const cmd_exp = try expandRouteText(gpa, cmd, work, target_name, root, "", "");
        defer gpa.free(cmd_exp);
        if (containsUnresolvedJobDir(cmd_exp)) return true;
    }

    var ro_buf: std.ArrayList(u8) = .empty;
    defer ro_buf.deinit(gpa);
    for (r.shares_ro, 0..) |sh, idx| {
        const s1 = try native_exec.replaceAll(gpa, sh, "{work_dir}", work);
        defer gpa.free(s1);
        const s2 = try native_exec.replaceAll(gpa, s1, "{target}", target_name);
        defer gpa.free(s2);
        if (containsUnresolvedJobDir(s2)) return true;
        if (idx > 0) try ro_buf.append(gpa, ':');
        try ro_buf.appendSlice(gpa, s2);
    }

    var rw_buf: std.ArrayList(u8) = .empty;
    defer rw_buf.deinit(gpa);
    for (r.shares_rw, 0..) |sh, idx| {
        const s1 = try native_exec.replaceAll(gpa, sh, "{work_dir}", work);
        defer gpa.free(s1);
        const s2 = try native_exec.replaceAll(gpa, s1, "{target}", target_name);
        defer gpa.free(s2);
        if (containsUnresolvedJobDir(s2)) return true;
        if (idx > 0) try rw_buf.append(gpa, ':');
        try rw_buf.appendSlice(gpa, s2);
    }

    for (r.args) |a| {
        if (try checkFullUnresolved(gpa, a, work, target_name, root, ro_buf.items, rw_buf.items)) return true;
    }
    for (r.env.entries) |ev| {
        if (try checkFullUnresolved(gpa, ev.value, work, target_name, root, ro_buf.items, rw_buf.items)) return true;
    }
    return false;
}

fn checkFullUnresolved(gpa: Allocator, text: []const u8, work: []const u8, target: []const u8, root: []const u8, ro: []const u8, rw: []const u8) Allocator.Error!bool {
    const a = try native_exec.replaceAll(gpa, text, "{work_dir}", work);
    defer gpa.free(a);
    const b = try native_exec.replaceAll(gpa, a, "{target}", target);
    defer gpa.free(b);
    const c = try native_exec.replaceAll(gpa, b, "{runtime_root}", root);
    defer gpa.free(c);
    const d = try native_exec.replaceAll(gpa, c, "{shares_ro}", ro);
    defer gpa.free(d);
    const e = try native_exec.replaceAll(gpa, d, "{shares_rw}", rw);
    defer gpa.free(e);
    return containsUnresolvedJobDir(e);
}

fn validateJobDir(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const fs = &s.filesystems;
    const j = fs.job_dir orelse {
        if (std.mem.indexOf(u8, fs.build_path, "{job_dir}") != null) {
            try e.append(gpa, try gpa.dupe(u8, "filesystems.build_path: {job_dir} needs filesystems.job_dir"));
        }
        if (std.mem.indexOf(u8, fs.tmp, "{job_dir}") != null) {
            try e.append(gpa, try gpa.dupe(u8, "filesystems.tmp: {job_dir} needs filesystems.job_dir"));
        }
        return;
    };

    try checkPlaceholders(gpa, "filesystems.job_dir", j, &placeholders_per_job, e);
    if (!std.mem.startsWith(u8, j, "/")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.job_dir: `{s}` is not an absolute path", .{j}));
    }
    if (std.mem.indexOf(u8, j, "{job}") == null) {
        try e.append(gpa, try gpa.dupe(u8, "filesystems.job_dir: must hold {job}, which makes the directory the job's own"));
    }
    if (hasParentDirComponent(j) or hasParentDirComponent(fs.build_path) or hasParentDirComponent(fs.tmp)) {
        try e.append(gpa, try gpa.dupe(u8, "filesystems.job_dir: job_dir, build_path and tmp must not contain `..`"));
    }
    if (!std.mem.eql(u8, s.scheduler.kind, "slurm")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.job_dir: needs scheduler.kind = \"slurm\", found `{s}`; the Slurm job id names the directory", .{s.scheduler.kind}));
    }
    const build_uses = std.mem.indexOf(u8, fs.build_path, "{job_dir}") != null;
    const tmp_uses = std.mem.indexOf(u8, fs.tmp, "{job_dir}") != null;
    if (!build_uses and !tmp_uses) {
        try e.append(gpa, try gpa.dupe(u8, "filesystems.job_dir: neither filesystems.build_path nor filesystems.tmp has {job_dir}"));
    } else {
        for (s.targets) |t| {
            if (t.route) |*r| {
                if (try routeNamesUnresolvedJobDir(gpa, t.name, fs.build_path, r)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route: {{work_dir}} is filesystems.build_path, whose {{job_dir}} is resolved inside the job, after the route has started", .{t.name}));
                }
            }
        }
    }
}

fn validateRoute(gpa: Allocator, t: []const u8, r: *const schema.Route, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const default_phases = r.phases.len == 1 and std.mem.eql(u8, r.phases[0], "build");
    const extra = r.args.len > 0 or !r.env.isEmpty() or r.runtime_root != null or
        r.shares_ro.len > 0 or r.shares_rw.len > 0 or r.receipt_digest_env != null or !default_phases;
    if (std.mem.eql(u8, r.kind, "none") and extra) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route: args, env, runtime_root, shares, receipt_digest_env and phases need kind command", .{t}));
    }
    for (r.phases) |p| {
        if (!std.mem.eql(u8, p, "build") and !std.mem.eql(u8, p, "sources")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route.phases: expected build or sources, found `{s}`", .{ t, p }));
        }
    }
    if (r.phases.len == 0) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route.phases: must not be empty", .{t}));
    }
    const args_key = try std.fmt.allocPrint(gpa, "targets.{s}.route.args", .{t});
    defer gpa.free(args_key);
    for (r.args) |a| try checkPlaceholders(gpa, args_key, a, &placeholders_route_all, e);
    for (r.env.entries) |ev| {
        const ek = try std.fmt.allocPrint(gpa, "targets.{s}.route.env.{s}", .{ t, ev.key });
        defer gpa.free(ek);
        try checkPlaceholders(gpa, ek, ev.value, &placeholders_route_all, e);
    }
    const env_key = try std.fmt.allocPrint(gpa, "targets.{s}.route.env", .{t});
    defer gpa.free(env_key);
    try validateEnvMap(gpa, env_key, r.env, e);
    const sh_key = try std.fmt.allocPrint(gpa, "targets.{s}.route.shares", .{t});
    defer gpa.free(sh_key);
    for (r.shares_ro) |sh| try checkPlaceholders(gpa, sh_key, sh, &placeholders_route_basic, e);
    for (r.shares_rw) |sh| try checkPlaceholders(gpa, sh_key, sh, &placeholders_route_basic, e);
    if (r.receipt_digest_env) |n| {
        if (!envNameOk(n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route.receipt_digest_env: use letters, digits and `_`", .{t}));
    }
}

fn validateSelect(gpa: Allocator, t: []const u8, sel: *const schema.Select, e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (!std.mem.startsWith(u8, sel.option, "--") or sel.option.len < 3 or std.mem.indexOfAny(u8, sel.option, "= ") != null) {
        const bare = std.mem.trimStart(u8, sel.option, "-");
        if (bare.len == 0 or std.mem.indexOfAny(u8, bare, "= ") != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.option: expected a long option with its leading dashes, such as `--name`, found `{s}`", .{ t, sel.option }));
        } else {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.option: expected a long option with its leading dashes, such as `--name`, found `{s}`; write `--{s}`", .{ t, sel.option, bare }));
        }
    }
    if (std.mem.trim(u8, sel.value, " \t\r\n").len == 0) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.value: must not be empty", .{t}));
    }
    if (sel.separator.len == 0) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.separator: must not be empty", .{t}));
    } else if (std.mem.indexOf(u8, sel.value, sel.separator) != null) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.value: contains the separator `{s}`", .{ t, sel.separator }));
    }
    if (!std.mem.eql(u8, sel.when_absent, "all") and !std.mem.eql(u8, sel.when_absent, "none")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.when_absent: expected all or none, found `{s}`", .{ t, sel.when_absent }));
    }
    for (sel.aliases) |alias| {
        const trimmed = std.mem.trim(u8, alias, " \t\r\n");
        if (trimmed.len == 0) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.aliases: an alias must not be empty", .{t}));
        } else if (!std.mem.eql(u8, trimmed, alias)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.aliases: `{s}` has surrounding whitespace, which no token of a line keeps", .{ t, alias }));
        } else if (sel.separator.len > 0 and std.mem.indexOf(u8, alias, sel.separator) != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.aliases: `{s}` contains the separator `{s}`", .{ t, alias, sel.separator }));
        } else if (std.mem.eql(u8, alias, sel.value)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.aliases: `{s}` repeats select.value", .{ t, alias }));
        }
    }
    if (sel.exclude_option) |x| {
        if (!std.mem.startsWith(u8, x, "--") or x.len < 3 or std.mem.indexOfAny(u8, x, "= ") != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.exclude_option: expected a long option with its leading dashes, such as `--name`, found `{s}`", .{ t, x }));
        } else if (std.mem.eql(u8, x, sel.option)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select.exclude_option: must differ from select.option", .{t}));
        }
    }
}

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| if (std.mem.eql(u8, h, needle)) return true;
    return false;
}

fn hasParentDirComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) return true;
    }
    return false;
}

fn validateListPolicy(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const policy = &(s.list orelse return);
    if (policy.allowed_options) |allowed| {
        for (allowed) |o| {
            const long = std.mem.startsWith(u8, o, "--") and o.len > 2;
            const short = !std.mem.startsWith(u8, o, "--") and std.mem.startsWith(u8, o, "-") and (std.unicode.utf8CountCodepoints(o) catch 0) == 2;
            if (!(long or short) or std.mem.indexOfAny(u8, o, "= \t") != null) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "list.allowed_options: `{s}` is not an option name with its leading dashes and without a value, such as `--rebuild` or `-f`", .{o}));
            }
        }
        for (s.targets) |t| {
            const sel = &(t.select orelse continue);
            if (!sel.strip and !containsStr(allowed, sel.option)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select: `{s}` stays on the line without `strip`, and list.allowed_options does not list it, so every line that carries it is refused", .{ t.name, sel.option }));
            }
            if (sel.exclude_option) |ex| {
                if (!sel.strip and !containsStr(allowed, ex)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.select: `{s}` stays on the line without `strip`, and list.allowed_options does not list it, so every line that carries it is refused", .{ t.name, ex }));
                }
            }
        }
    }
    for (policy.refuse_written) |o| {
        const long = std.mem.startsWith(u8, o, "--") and o.len > 2;
        const short = !std.mem.startsWith(u8, o, "--") and std.mem.startsWith(u8, o, "-") and (std.unicode.utf8CountCodepoints(o) catch 0) == 2;
        if (!(long or short) or std.mem.indexOfAny(u8, o, "= \t") != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "list.refuse_written: `{s}` is not an option name with its leading dashes and without a value, such as `--force` or `-f`", .{o}));
        }
    }
    if (policy.easyconfig_trees) |trees| {
        for (trees) |tree| {
            if (!std.mem.startsWith(u8, tree, "/") or hasParentDirComponent(tree)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "list.easyconfig_trees: `{s}` is not an absolute path without `..`", .{tree}));
            }
        }
    }
}

fn validateEessiTarget(gpa: Allocator, t: *const schema.Target, e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (t.cpu_target) |c| {
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(gpa);
        var it = std.mem.splitScalar(u8, c, '/');
        while (it.next()) |p| try parts.append(gpa, p);
        const arch_ok = parts.items.len >= 2 and parts.items.len <= 3 and
            (std.mem.eql(u8, parts.items[0], "x86_64") or
                std.mem.eql(u8, parts.items[0], "aarch64") or
                std.mem.eql(u8, parts.items[0], "riscv64") or
                std.mem.eql(u8, parts.items[0], "ppc64le"));
        var parts_ok = arch_ok;
        if (parts_ok) {
            for (parts.items) |p| {
                if (p.len == 0 or hasWhitespace(p)) {
                    parts_ok = false;
                    break;
                }
            }
        }
        if (!parts_ok) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.cpu_target: expected an EESSI CPU subdirectory such as `x86_64/amd/zen4` or `aarch64/neoverse_v1`, found `{s}`", .{ t.name, c }));
        }
    }
    if (t.accel_target) |a| {
        if (a.len > 0) {
            const nvidia = if (std.mem.startsWith(u8, a, "accel/nvidia/cc")) blk: {
                const cc = a["accel/nvidia/cc".len..];
                if (cc.len == 0) break :blk false;
                for (cc) |b| if (!std.ascii.isDigit(b)) break :blk false;
                break :blk true;
            } else false;
            const amd = if (std.mem.startsWith(u8, a, "accel/amd/gfx")) blk: {
                const g = a["accel/amd/gfx".len..];
                if (g.len == 0) break :blk false;
                for (g) |b| if (!(std.ascii.isDigit(b) or (b >= 'a' and b <= 'f'))) break :blk false;
                break :blk true;
            } else false;
            if (!(nvidia or amd)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.accel_target: expected `accel/nvidia/cc<digits>` or `accel/amd/gfx<hex>`, found `{s}`", .{ t.name, a }));
            }
        }
    }
}

fn isSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |b| if (!(std.ascii.isDigit(b) or (b >= 'a' and b <= 'f'))) return false;
    return true;
}

fn anchorSbatchOk(words: []const []const u8) bool {
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const arg = words[i];
        if (arg.len < 2 or arg[0] != '-') return false;
        const banned = [_][]const u8{
            "--wrap", "--export", "--uid", "--gid", "--chdir", "--output", "--error", "--job-name", "--parsable", "--input",
        };
        for (banned) |b| {
            if (std.mem.eql(u8, arg, b) or (std.mem.startsWith(u8, arg, b) and arg.len > b.len and arg[b.len] == '=')) return false;
        }
        const shorts = [_][]const u8{ "-o", "-e", "-J", "-D", "-W", "-i" };
        for (shorts) |s| if (std.mem.eql(u8, arg, s) or std.mem.startsWith(u8, arg, s)) return false;
        const allow = [_][]const u8{ "--account", "--partition", "--qos", "--time", "--reservation", "--comment", "--clusters" };
        var kind: u2 = 0;
        for (allow) |a| {
            if (std.mem.eql(u8, arg, a)) kind = 2;
            if (std.mem.startsWith(u8, arg, a) and arg.len > a.len and arg[a.len] == '=') kind = 1;
        }
        const allow_short = [_][]const u8{ "-A", "-p", "-q", "-t", "-M" };
        for (allow_short) |s| {
            if (std.mem.eql(u8, arg, s)) kind = 2;
        }
        if (kind == 0) return false;
        if (kind == 2) {
            if (i + 1 >= words.len) return false;
            i += 1;
            if (words[i].len == 0 or words[i][0] == '-') return false;
        }
    }
    return true;
}

fn keepEnvName(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(s[0] == '_' or std.ascii.isAlphabetic(s[0]))) return false;
    for (s) |b| if (!(b == '_' or std.ascii.isAlphanumeric(b))) return false;
    return true;
}

fn refuseRepoUrl(gpa: Allocator, key: []const u8, u: []const u8, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const t = std.mem.trim(u8, u, " \t\r\n");
    const bad = t.len == 0 or t[0] == '-' or std.mem.indexOfAny(u8, t, " \t\r\n\"'`$") != null or std.mem.startsWith(u8, t, "ext::");
    const ok = std.mem.startsWith(u8, t, "https://") or std.mem.startsWith(u8, t, "ssh://") or std.mem.startsWith(u8, t, "git://") or std.mem.startsWith(u8, t, "git@");
    if (bad or !ok) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.{s}: `{s}` is not a repository URL", .{ key, u }));
    }
}

fn planningDirOk(template: []const u8) bool {
    if (template.len == 0) return false;
    var i: usize = 0;
    var abs = false;
    var seen = false;
    while (i < template.len) {
        if (template[i] == '/') {
            if (!seen) abs = true;
            i += 1;
            continue;
        }
        if (i + 1 < template.len and template[i] == '$' and template[i + 1] == '{') {
            const after = template[i + 2 ..];
            const j = std.mem.indexOfScalar(u8, after, '}') orelse return false;
            if (!envNameOk(after[0..j])) return false;
            if (!seen) abs = true;
            seen = true;
            i += 2 + j + 1;
            continue;
        }
        const start = i;
        while (i < template.len and template[i] != '/') i += 1;
        const comp = template[start..i];
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
        seen = true;
    }
    return abs and seen;
}

fn globChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '+' or c == '*' or c == '?';
}

fn validateModuleEnv(gpa: Allocator, path: []const u8, m: schema.ModuleEnv, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const slash = std.mem.indexOfScalar(u8, m.module, '/');
    var ok = false;
    if (slash) |i| {
        const name = m.module[0..i];
        const version = m.module[i + 1 ..];
        ok = name.len > 0 and version.len > 0 and std.mem.indexOfScalar(u8, version, '/') == null;
        if (ok) {
            for (name) |c| if (!globChar(c)) {
                ok = false;
                break;
            };
        }
        if (ok) {
            for (version) |c| if (!globChar(c)) {
                ok = false;
                break;
            };
        }
    }
    if (!ok) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.module: `{s}` is not a `Name/version` glob of letters, digits, `._-+`, `*` and `?`, such as `OpenMPI/*`", .{ path, m.module }));
    }
    if (m.provider) |k| {
        if (!nameOk(k)) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.provider: `{s}` is not a provider key", .{ path, k }));
    }
    var reason_bad = std.mem.trim(u8, m.reason, " \t\r\n").len == 0;
    if (!reason_bad) {
        for (m.reason) |c| if (std.ascii.isControl(c)) {
            reason_bad = true;
            break;
        };
    }
    if (reason_bad) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.reason: give one line saying why the site adds the settings, such as a ticket", .{path}));
    }
    if (m.set.isEmpty()) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.set: names no variable", .{path}));
    const set_path = try std.fmt.allocPrint(gpa, "{s}.set", .{path});
    defer gpa.free(set_path);
    try validateEnvMap(gpa, set_path, m.set, e);
    for (m.set.entries) |ent| {
        var bad = false;
        for (ent.value) |c| if (std.ascii.isControl(c) or c == '"' or c == '\\') {
            bad = true;
            break;
        };
        if (bad) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.set.{s}: the value has a quote, a backslash or a control character, which the modulefile line cannot carry as written", .{ path, ent.key }));
        }
    }
}

fn wordOk(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '+' or b == '-')) return false;
    }
    return true;
}

fn validateInstall(gpa: Allocator, inst: schema.Install, e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (!std.mem.startsWith(u8, inst.root, "/")) try e.append(gpa, try gpa.dupe(u8, "install.root: not an absolute path"));
    if (inst.asset_dir) |d| if (!std.mem.startsWith(u8, d, "/")) try e.append(gpa, try gpa.dupe(u8, "install.asset_dir: not an absolute path"));
    if (inst.proxy) |p| {
        if (!std.mem.startsWith(u8, p, "http://") and !std.mem.startsWith(u8, p, "https://") and !std.mem.startsWith(u8, p, "socks5://")) {
            try e.append(gpa, try gpa.dupe(u8, "install.proxy: not an http://, https:// or socks5:// URL"));
        }
    }
    if (inst.timeout_seconds == 0) try e.append(gpa, try gpa.dupe(u8, "install.timeout_seconds: at least 1"));
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (inst.tools) |t| {
        const at = try std.fmt.allocPrint(gpa, "install.tools.{s}", .{t.name});
        defer gpa.free(at);
        if (!wordOk(t.name) or !wordOk(t.version)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: name and version are words of letters, digits, `.`, `_`, `+` and `-`", .{at}));
        }
        if ((try seen.getOrPut(gpa, t.name)).found_existing) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: listed twice", .{at}));
        }
        if (!std.mem.startsWith(u8, t.url, "https://")) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.url: not an https:// URL", .{at}));
        if (!isSha256(t.sha256)) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.sha256: not 64 lowercase hex digits", .{at}));
        if (t.member != null and t.program_sha256 != null) {
            const mem = t.member.?;
            var member_bad = std.mem.startsWith(u8, mem, "/");
            if (!member_bad) {
                var it = std.mem.splitScalar(u8, mem, '/');
                while (it.next()) |c| {
                    if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) {
                        member_bad = true;
                        break;
                    }
                }
            }
            if (member_bad) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.member: a relative path inside the archive, with no `.` or `..`", .{at}));
            if (!isSha256(t.program_sha256.?)) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.program_sha256: not 64 lowercase hex digits", .{at}));
        } else if (t.member != null or t.program_sha256 != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: member and program_sha256 go together", .{at}));
        }
    }
}

fn validateBuildTypes(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    for (s.build_types.entries) |ent| {
        const name = ent.key;
        const bt = ent.value;
        if (!nameOk(name)) try e.append(gpa, try std.fmt.allocPrint(gpa, "build_types.{s}: use letters, digits, `.`, `_` and `-`", .{name}));
        if (bt.install_root) |r| {
            if (!std.mem.startsWith(u8, r, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "build_types.{s}.install_root: not an absolute path", .{name}));
        }
        for (bt.refuse_options) |p| {
            if (!std.mem.startsWith(u8, p, "--")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "build_types.{s}.refuse_options: `{s}` is not a pattern of a long option, `--name*`", .{ name, p }));
            }
        }
        for (bt.refuse_easyconfigs) |p| {
            if (p.len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "build_types.{s}: an empty pattern refuses everything", .{name}));
        }
        for (bt.refuse_text) |p| {
            if (p.len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "build_types.{s}: an empty pattern refuses everything", .{name}));
        }
    }
}

fn validateBuildWrappers(gpa: Allocator, s: *const schema.Site, e: *std.ArrayList([]u8)) Allocator.Error!void {
    for (s.build_wrappers.entries) |ent| {
        if (std.mem.indexOfScalar(u8, ent.key, '/') != null or !std.mem.endsWith(u8, ent.key, ".eb")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "build_wrappers: `{s}` is not an easyconfig file name, such as `X-1.0.eb`", .{ent.key}));
        }
        if (ent.value.len == 0 or ent.value[0].len == 0) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "build_wrappers.\"{s}\": names no command", .{ent.key}));
        }
    }
}

fn validateEasyblocks(gpa: Allocator, p: schema.EasyblocksPins, e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (!std.mem.startsWith(u8, p.cache, "/")) try e.append(gpa, try gpa.dupe(u8, "easyblocks_pins.cache: must be an absolute path"));
    if (!std.mem.startsWith(u8, p.git, "/")) try e.append(gpa, try gpa.dupe(u8, "easyblocks_pins.git: not an absolute path; no program is looked up on PATH"));
    if (!std.mem.startsWith(u8, p.url, "https://") and !std.mem.startsWith(u8, p.url, "ssh://") and !std.mem.startsWith(u8, p.url, "file://")) {
        try e.append(gpa, try gpa.dupe(u8, "easyblocks_pins.url: must start with https://, ssh:// or file://"));
    }
    for (p.cache) |c| if (std.ascii.isWhitespace(c) or c == ',') {
        try e.append(gpa, try gpa.dupe(u8, "easyblocks_pins.cache: must hold no whitespace or comma, since its files go into an option value"));
        break;
    };
    if (p.timeout_seconds == 0) try e.append(gpa, try gpa.dupe(u8, "easyblocks_pins.timeout_seconds: must be at least 1"));
}

fn relInside(v: []const u8) bool {
    if (v.len == 0 or std.mem.startsWith(u8, v, "/")) return false;
    var it = std.mem.splitScalar(u8, v, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return false;
    return true;
}

fn validateBuiltSource(gpa: Allocator, i: usize, b: schema.BuiltSource, e: *std.ArrayList([]u8)) Allocator.Error!void {
    const at = try std.fmt.allocPrint(gpa, "built_sources[{d}]", .{i});
    defer gpa.free(at);
    if (!std.mem.startsWith(u8, b.git, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.git: `{s}` is not an absolute path", .{ at, b.git }));
    const paths = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "tree", .v = b.tree },
        .{ .k = "tarball", .v = b.tarball },
        .{ .k = "recipes", .v = b.recipes },
    };
    for (paths) |p| {
        if (!relInside(p.v)) try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.{s}: `{s}` is not a path inside filesystems.configs_repo", .{ at, p.k, p.v }));
    }
    if (b.top.len == 0 or std.mem.eql(u8, b.top, ".") or std.mem.eql(u8, b.top, "..") or std.mem.indexOfScalar(u8, b.top, '/') != null) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}.top: `{s}` is not one directory name", .{ at, b.top }));
    }
}

fn dupName(gpa: Allocator, key: []const u8, n: []const u8, seen: *std.StringHashMapUnmanaged(void), e: *std.ArrayList([]u8)) Allocator.Error!void {
    if (!envNameOk(n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.{s}: `{s}` is not a variable name", .{ key, n }));
    if ((try seen.getOrPut(gpa, n)).found_existing) try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.{s}: duplicate variable `{s}`", .{ key, n }));
}

fn validateEnvironment(gpa: Allocator, env: schema.EnvironmentPolicy, e: *std.ArrayList([]u8)) Allocator.Error!void {
    var seen_r: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_r.deinit(gpa);
    for (env.refuse) |n| try dupName(gpa, "refuse", n, &seen_r, e);
    var seen_d: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_d.deinit(gpa);
    for (env.drop) |n| try dupName(gpa, "drop", n, &seen_d, e);
    for (env.refuse) |n| {
        if (containsStr(env.drop, n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.drop: `{s}` is in environment.refuse too", .{n}));
    }
    var seen_k: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_k.deinit(gpa);
    for (env.keep) |n| {
        try dupName(gpa, "keep", n, &seen_k, e);
        if (containsStr(env.refuse, n) or containsStr(env.drop, n)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.keep: `{s}` is in environment.refuse or environment.drop too", .{n}));
        }
    }
    for (env.set.entries) |ent| {
        if (!envNameOk(ent.key)) try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.set: `{s}` is not a variable name", .{ent.key}));
        if (containsStr(env.keep, ent.key) or containsStr(env.refuse, ent.key) or containsStr(env.drop, ent.key)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.set: `{s}` is in environment.keep, refuse or drop too", .{ent.key}));
        }
        if (std.mem.indexOfScalar(u8, ent.value, 0) != null) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "environment.set.{s}: the value holds a NUL byte", .{ent.key}));
        }
    }
}

/// Full semantic validation (exact parity with `site::validate`).
pub fn validate(gpa: Allocator, s: *const schema.Site, lists_dir: ?[]const u8) Allocator.Error![][]u8 {
    var e: std.ArrayList([]u8) = .empty;
    errdefer {
        for (e.items) |m| gpa.free(m);
        e.deinit(gpa);
    }

    if (s.schema_version != 1) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "schema_version: expected 1, found {d}", .{s.schema_version}));
    }
    if (!std.mem.eql(u8, s.kind, "site")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "kind: expected \"site\", found \"{s}\"", .{s.kind}));
    }
    if (!nameOk(s.site.name)) {
        try e.append(gpa, try gpa.dupe(u8, "site.name: use letters, digits, `.`, `_` and `-`"));
    }

    switch (s.site.env_overrides) {
        .mode => |m| {
            if (!std.mem.eql(u8, m, "all") and !std.mem.eql(u8, m, "none")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: expected \"all\", \"none\" or an array of dotted keys, found `{s}`", .{ env_overrides_key, m }));
            }
        },
        .keys => |keys| {
            for (keys) |k| {
                var parts_ok = true;
                var it = std.mem.splitScalar(u8, k, '.');
                while (it.next()) |p| {
                    if (p.len == 0) {
                        parts_ok = false;
                        break;
                    }
                    for (p) |c| {
                        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) {
                            parts_ok = false;
                            break;
                        }
                    }
                }
                if (!parts_ok) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: `{s}` is not a dotted key in lowercase, such as `filesystems.scratch`", .{ env_overrides_key, k }));
                } else if (std.mem.eql(u8, k, env_overrides_key)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: `{s}` is set in the site file only", .{ env_overrides_key, k }));
                }
            }
        },
    }

    if (s.site.project) |p| {
        if (!nameOk(p)) try e.append(gpa, try gpa.dupe(u8, "site.project: use letters, digits, `.`, `_` and `-`"));
    }
    if (s.site.tools) |t| {
        const specs = [_]struct { k: []const u8, sp: ?schema.ToolSpec }{
            .{ .k = "eb_stack", .sp = t.eb_stack },
            .{ .k = "eb_keep_logs", .sp = t.eb_keep_logs },
            .{ .k = "eb_staged_rebuild", .sp = t.eb_staged_rebuild },
            .{ .k = "eb_local", .sp = t.eb_local },
        };
        for (specs) |item| {
            if (item.sp) |sp| {
                if (sp.min_version) |v| {
                    if (try tools_mod.parseVersion(gpa, v)) |pv| {
                        gpa.free(pv);
                    } else {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "site.tools.{s}.min_version: `{s}` is not dotted numbers", .{ item.k, v }));
                    }
                }
            }
        }
    }

    if (!std.mem.eql(u8, s.scheduler.kind, "slurm") and !std.mem.eql(u8, s.scheduler.kind, "local")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "scheduler.kind: expected slurm or local, found `{s}`", .{s.scheduler.kind}));
    }
    if (std.mem.eql(u8, s.scheduler.kind, "slurm")) {
        var words = std.mem.tokenizeAny(u8, s.scheduler.launch, " \t\r\n");
        const prog = words.next();
        if (prog == null) {
            try e.append(gpa, try gpa.dupe(u8, "scheduler.launch: required with kind = \"slurm\""));
        } else if (!std.mem.startsWith(u8, prog.?, "/")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "scheduler.launch: `{s}` is not an absolute path; no program is looked up on PATH", .{prog.?}));
        }
    }
    try validateEnvMap(gpa, "scheduler.env", s.scheduler.env, &e);
    try checkPlaceholders(gpa, "scheduler.job_name_template", s.scheduler.job_name_template, &placeholders_job_name, &e);

    if (s.targets.len == 0) {
        try e.append(gpa, try gpa.dupe(u8, "targets: at least one target is required"));
    }
    var seen_targets: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_targets.deinit(gpa);
    for (s.targets) |*t| {
        if (!nameOk(t.name)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets: invalid name `{s}`", .{t.name}));
        } else if (std.mem.eql(u8, t.name, ".") or std.mem.eql(u8, t.name, "..")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets: invalid name `{s}`; a target name is a directory name, of its log directory and wherever {{target}} expands", .{t.name}));
        }
        const gop = try seen_targets.getOrPut(gpa, t.name);
        if (gop.found_existing) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "targets: duplicate name `{s}`", .{t.name}));
        }
        if (t.route) |*r| {
            if (std.mem.eql(u8, r.kind, "none")) {} else if (std.mem.eql(u8, r.kind, "command")) {
                const cmd_ok = if (r.command) |c| std.mem.trim(u8, c, " \t\r\n").len > 0 else false;
                if (!cmd_ok) try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route: kind command needs `command`", .{t.name}));
            } else {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.route.kind: expected none or command, found `{s}`", .{ t.name, r.kind }));
            }
            try validateRoute(gpa, t.name, r, &e);
        }
        if (t.select) |*sel| try validateSelect(gpa, t.name, sel, &e);
        for (t.package_env.entries) |pe| {
            const pkey = try std.fmt.allocPrint(gpa, "targets.{s}.package_env.{s}", .{ t.name, pe.key });
            defer gpa.free(pkey);
            try validateEnvMap(gpa, pkey, pe.value, &e);
        }
        if (s.eessiOn() != null) try validateEessiTarget(gpa, t, &e);
        if (lists_dir) |ldir| {
            const lists_real = eb.realpathAlloc(gpa, ldir) catch |err| blk: {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(gpa, se) else @errorName(err);
                try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.build_lists: cannot resolve {s}: {s}", .{ t.name, ldir, detail }));
                break :blk null;
            };
            defer if (lists_real) |p| gpa.free(p);
            if (lists_real) |root| {
                for (t.build_lists) |l| {
                    if (!relInside(l)) {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.build_lists: `{s}` is not inside {s}", .{ t.name, l, ldir }));
                        continue;
                    }
                    const full = try std.fs.path.join(gpa, &.{ ldir, l });
                    defer gpa.free(full);
                    const resolved = eb.realpathAlloc(gpa, full) catch {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.build_lists: `{s}` not found in {s}", .{ t.name, l, ldir }));
                        continue;
                    };
                    defer gpa.free(resolved);
                    const under = std.mem.eql(u8, resolved, root) or (std.mem.startsWith(u8, resolved, root) and resolved.len > root.len and resolved[root.len] == '/');
                    const is_file = if (zc.fsx.statAt(zc.fsx.cwd, resolved, false)) |st| st.isReg() and !st.isLink() else |_| false;
                    if (!under or !is_file) {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}.build_lists: `{s}` is not inside {s}", .{ t.name, l, ldir }));
                    }
                }
            }
        }
    }

    try validateListPolicy(gpa, s, &e);

    const fs = &s.filesystems;
    if (!std.mem.eql(u8, fs.export_install_vars, "single") and !std.mem.eql(u8, fs.export_install_vars, "split")) {
        try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.export_install_vars: expected single or split, found `{s}`", .{fs.export_install_vars}));
    }
    if (s.eessiOn()) |es| {
        if (es.site_install and std.mem.eql(u8, fs.export_install_vars, "split")) {
            try e.append(gpa, try gpa.dupe(u8, "filesystems.export_install_vars: `split` with modules.eessi.site_install; EasyBuild prefers EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES to the EASYBUILD_INSTALLPATH EESSI-extend sets when it loads, so every install would land outside the EESSI tree, where the install path checks of the EESSI hooks do not apply: use `single`"));
        }
    }

    const req_fs = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "scratch", .v = fs.scratch },
        .{ .k = "tmp", .v = fs.tmp },
        .{ .k = "build_path", .v = fs.build_path },
        .{ .k = "install_root", .v = fs.install_root },
        .{ .k = "log_root", .v = fs.log_root },
    };
    for (req_fs) |item| {
        if (std.mem.trim(u8, item.v, " \t\r\n").len == 0) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.{s}: must not be empty", .{item.k}));
        }
    }
    try checkPlaceholders(gpa, "filesystems.build_path", fs.build_path, &placeholders_build_path, &e);
    const tmp_no_target = try native_exec.replaceAll(gpa, fs.tmp, "{target}", "");
    defer gpa.free(tmp_no_target);
    try checkPlaceholders(gpa, "filesystems.tmp", tmp_no_target, &.{"job_dir"}, &e);
    for (fs.source_paths) |p| try checkPlaceholders(gpa, "filesystems.source_paths", p, &placeholders_sources, &e);

    const shared_fs = [_]struct { k: []const u8, v: ?[]const u8 }{
        .{ .k = "scratch", .v = fs.scratch },
        .{ .k = "tmp", .v = fs.tmp },
        .{ .k = "install_root", .v = fs.install_root },
        .{ .k = "log_root", .v = fs.log_root },
        .{ .k = "shard_dir", .v = fs.shard_dir },
        .{ .k = "configs_repo", .v = fs.configs_repo },
    };
    for (shared_fs) |item| {
        if (item.v) |v| {
            if (std.mem.indexOf(u8, v, "{target}") != null) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.{s}: {{target}} expands in filesystems.build_path, filesystems.source_paths and rebuild.state_root only", .{item.k}));
            }
            if (!std.mem.eql(u8, item.k, "tmp") and std.mem.indexOf(u8, v, "{job_dir}") != null) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "filesystems.{s}: {{job_dir}} expands in filesystems.build_path and filesystems.tmp only", .{item.k}));
            }
        }
    }
    try validateJobDir(gpa, s, &e);

    if (s.admission) |a| {
        if (!std.mem.eql(u8, a.lock_kind, "flock") and !std.mem.eql(u8, a.lock_kind, "posix")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "admission.lock_kind: expected flock or posix, found `{s}`", .{a.lock_kind}));
        }
        if (a.enabled and a.default_footprint == null) {
            try e.append(gpa, try gpa.dupe(u8, "admission.default_footprint: required when admission is enabled"));
        }
        if (a.quota_cmd != null) {
            try e.append(gpa, try gpa.dupe(u8, "admission.quota_cmd: removed in 0.11.0; eb-pipeline has no shell command line run: set quota_gpfs and quota_user to read a GPFS quota, or quota_json"));
        }
        if (a.live_jobs_cmd != null) {
            try e.append(gpa, try gpa.dupe(u8, "admission.live_jobs_cmd: removed in 0.11.0; eb-pipeline has no shell command line run: set live_jobs_user, and live_jobs_skip for the job names that do not count"));
        }
        if (a.quota_gpfs != null and a.quota_json != null) {
            try e.append(gpa, try gpa.dupe(u8, "admission: quota_gpfs and quota_json are two quota sources; set one"));
        }
        if ((a.quota_gpfs != null) != (a.quota_user != null)) {
            try e.append(gpa, try gpa.dupe(u8, "admission.quota_user: set it with quota_gpfs, and only then"));
        }
        if ((a.quota_gpfs != null) != (a.mmlsquota != null)) {
            try e.append(gpa, try gpa.dupe(u8, "admission.mmlsquota: the absolute path of mmlsquota, set with quota_gpfs, and only then"));
        }
        if (a.live_jobs_user == null and a.live_jobs_skip.len > 0) {
            try e.append(gpa, try gpa.dupe(u8, "admission: live_jobs_skip is only read with live_jobs_user"));
        }
        if (a.live_jobs_user != null and s.scheduler.squeue == null) {
            try e.append(gpa, try gpa.dupe(u8, "admission.live_jobs_user: needs scheduler.squeue, the absolute path of squeue"));
        }
        if (a.anchor.len > 0) {
            const need = [_]struct { k: []const u8, v: ?[]const u8 }{
                .{ .k = "sbatch", .v = s.scheduler.sbatch },
                .{ .k = "squeue", .v = s.scheduler.squeue },
                .{ .k = "scancel", .v = s.scheduler.scancel },
            };
            for (need) |n| {
                if (n.v == null) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "admission.anchor: needs scheduler.{s}, the absolute path of {s}", .{ n.k, n.k }));
                }
            }
        }
        const named = [_]struct { k: []const u8, v: ?[]const u8 }{
            .{ .k = "quota_gpfs", .v = a.quota_gpfs },
            .{ .k = "quota_user", .v = a.quota_user },
            .{ .k = "live_jobs_user", .v = a.live_jobs_user },
        };
        for (named) |n| {
            if (n.v) |v| {
                if (v.len == 0 or std.mem.startsWith(u8, v, "-")) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "admission.{s}: empty, or read as an option", .{n.k}));
                }
            }
        }
        for (a.live_jobs_skip) |p| {
            if (p.len == 0) try e.append(gpa, try gpa.dupe(u8, "admission.live_jobs_skip: an empty prefix leaves out every job"));
        }
        if (a.anchor.len > 0 and !anchorSbatchOk(a.anchor)) {
            try e.append(gpa, try gpa.dupe(u8, "admission.anchor: an argument is not an sbatch option the anchor takes; run sets the script, the job name and the output"));
        }
        if (!envNameOk(a.job_id_env)) {
            try e.append(gpa, try gpa.dupe(u8, "admission.job_id_env: use letters, digits and `_`"));
        }
        if (a.attempts == 0) {
            try e.append(gpa, try gpa.dupe(u8, "admission.attempts: must be at least 1"));
        }
    }

    if (s.shards) |sh| {
        var seen_dirs: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_dirs.deinit(gpa);
        for (sh.installed_modules_dirs) |path| {
            if ((try seen_dirs.getOrPut(gpa, path)).found_existing) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.installed_modules_dirs: duplicate path `{s}`", .{path}));
            }
        }
        var seen_env: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_env.deinit(gpa);
        for (sh.installed_modules_dirs_from_env) |n| {
            if (!envNameOk(n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.installed_modules_dirs_from_env: `{s}` is not a variable name", .{n}));
            if ((try seen_env.getOrPut(gpa, n)).found_existing) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.installed_modules_dirs_from_env: duplicate variable `{s}`", .{n}));
            }
        }
        const env_lists = [_]struct { k: []const u8, names: []const []const u8 }{
            .{ .k = "easyconfigs_from_env", .names = sh.easyconfigs_from_env },
            .{ .k = "build_robot_paths_from_env", .names = sh.build_robot_paths_from_env },
        };
        for (env_lists) |el| {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(gpa);
            for (el.names) |n| {
                if (!envNameOk(n)) try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.{s}: `{s}` is not a variable name", .{ el.k, n }));
                if ((try seen.getOrPut(gpa, n)).found_existing) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.{s}: duplicate variable `{s}`", .{ el.k, n }));
                }
            }
        }
        if (sh.easyconfigs_repo) |repo| {
            if (!std.mem.startsWith(u8, repo, "/")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.easyconfigs_repo: `{s}` is not an absolute path", .{repo}));
            }
            if (sh.build_robot_paths_from_env.len == 0 and !sh.planning_robot_paths) {
                try e.append(gpa, try gpa.dupe(u8, "shards.easyconfigs_repo: needs build_robot_paths_from_env or planning_robot_paths, which --materialize requires"));
            }
        } else if (sh.build_robot_paths_from_env.len > 0) {
            try e.append(gpa, try gpa.dupe(u8, "shards.build_robot_paths_from_env: has no effect without easyconfigs_repo"));
        }
        if (sh.git) |g| {
            if (!std.mem.startsWith(u8, g, "/")) {
                try e.append(gpa, try gpa.dupe(u8, "shards.git: not an absolute path; no program is looked up on PATH"));
            }
        }
        if (sh.easyconfigs_url != null and sh.easyconfigs_repo == null) {
            try e.append(gpa, try gpa.dupe(u8, "shards.easyconfigs_url: needs easyconfigs_repo"));
        } else if (sh.easyconfigs_url != null and sh.git == null) {
            try e.append(gpa, try gpa.dupe(u8, "shards.easyconfigs_url: needs shards.git, the absolute path of git"));
        } else if (sh.easyconfigs_url == null and sh.easyconfigs_fallback_urls.len > 0) {
            try e.append(gpa, try gpa.dupe(u8, "shards.easyconfigs_fallback_urls: has no effect without easyconfigs_url"));
        }
        if (sh.easyconfigs_url) |u| try refuseRepoUrl(gpa, "easyconfigs_url", u, &e);
        for (sh.easyconfigs_fallback_urls) |u| try refuseRepoUrl(gpa, "easyconfigs_fallback_urls", u, &e);
        if (std.mem.trim(u8, sh.easyconfigs_branch, " \t\r\n").len == 0 or std.mem.startsWith(u8, sh.easyconfigs_branch, "-")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.easyconfigs_branch: `{s}` is not a branch name", .{sh.easyconfigs_branch}));
        }
        for (sh.planning_module_dirs, 0..) |d, i| {
            if (!planningDirOk(d)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.planning_module_dirs[{d}]: `{s}` is not an absolute path whose ${{NAME}} are variable names", .{ i, d }));
            }
        }
        for (sh.planning_modulepath_match, 0..) |g, i| {
            if (std.mem.trim(u8, g, " \t\r\n").len == 0) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "shards.planning_modulepath_match[{d}]: must not be empty", .{i}));
            }
        }
        if (sh.enabled and sh.count >= 2 and sh.easyconfigs.len == 0 and sh.easyconfigs_from_env.len == 0 and !sh.planning_robot_paths) {
            try e.append(gpa, try gpa.dupe(u8, "shards.easyconfigs: at least one tree is required when count >= 2"));
        }
        if (sh.prelude_concurrency < 1) {
            try e.append(gpa, try gpa.dupe(u8, "shards.prelude_concurrency: must be at least 1"));
        }
    }

    try validateResume(gpa, s, &e);
    try validateAttest(gpa, s, &e);

    if (s.sources) |src| {
        if (src.cache) |cache| {
            if (cache.publish_for.len == 0) try e.append(gpa, try gpa.dupe(u8, "sources.cache.publish_for: use read-only mode to disable publication"));
            for (cache.publish_for, 0..) |name, i| {
                if (!nameOk(name)) try e.append(gpa, try gpa.dupe(u8, "sources.cache.publish_for: expected a build type name"));
                for (cache.publish_for[0..i]) |prior| {
                    if (std.mem.eql(u8, name, prior)) {
                        try e.append(gpa, try gpa.dupe(u8, "sources.cache.publish_for: duplicate build type"));
                        break;
                    }
                }
            }
            if (try @import("source_cache.zig").validate(gpa, cache, fs.source_paths)) |problem| {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.cache: {s}", .{problem}));
            }
        }
        for (src.assets, 0..) |asset, i| {
            if (std.mem.trim(u8, asset.path, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.assets[{d}].path: must not be empty", .{i}));
            if (std.mem.trim(u8, asset.url, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.assets[{d}].url: must not be empty", .{i}));
            if (std.mem.trim(u8, asset.consumer, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.assets[{d}].consumer: must not be empty", .{i}));
            var sha_ok = asset.sha256.len == 64;
            if (sha_ok) {
                for (asset.sha256) |b| if (!(std.ascii.isDigit(b) or (b >= 'a' and b <= 'f'))) {
                    sha_ok = false;
                    break;
                };
            }
            if (!sha_ok) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.assets[{d}].sha256: expected 64 lowercase hexadecimal digits", .{i}));
            if (asset.local_name) |ln| {
                const bad_ln = ln.len == 0 or
                    std.mem.indexOfAny(u8, ln, "/\\") != null or
                    std.mem.eql(u8, ln, ".") or
                    std.mem.eql(u8, ln, "..");
                if (bad_ln) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.assets[{d}].local_name: expected one file name", .{i}));
            }
        }
        for (src.foreign, 0..) |f, i| {
            if (std.mem.trim(u8, f.source, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.foreign[{d}].source: must not be empty", .{i}));
            if (std.mem.trim(u8, f.format, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.foreign[{d}].format: must not be empty", .{i}));
            if (std.mem.trim(u8, f.toolchain, " \t\r\n").len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "sources.foreign[{d}].toolchain: must not be empty", .{i}));
        }
        for (src.offline_wrapper) |part| {
            if (part.len == 0) {
                try e.append(gpa, try gpa.dupe(u8, "sources.offline_wrapper: entries must not be empty"));
                break;
            }
        }
    }

    for (s.modules.init) |m| {
        if (hasWhitespace(m)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "modules.init: `{s}` has white space; an entry is one module name, so give each module its own entry", .{m}));
        }
    }
    for (s.modules.package_env.entries) |pe| {
        const pkey = try std.fmt.allocPrint(gpa, "modules.package_env.{s}", .{pe.key});
        defer gpa.free(pkey);
        try validateEnvMap(gpa, pkey, pe.value, &e);
    }
    for (s.modules.env, 0..) |m, i| {
        const pkey = try std.fmt.allocPrint(gpa, "modules.env[{d}]", .{i});
        defer gpa.free(pkey);
        try validateModuleEnv(gpa, pkey, m, &e);
    }
    if (s.eessiOn()) |layer| {
        if (!envNameOk(layer.cpu_override_var)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "modules.eessi.cpu_override_var: `{s}` is not an environment variable name", .{layer.cpu_override_var}));
        }
        if (!envNameOk(layer.accel_override_var)) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "modules.eessi.accel_override_var: `{s}` is not an environment variable name", .{layer.accel_override_var}));
        }
    }
    if (s.modules.shell != null) {
        try e.append(gpa, try gpa.dupe(u8, "modules.shell: removed in 0.11.0; eb-pipeline runs no shell around a step, and loads modules through Lmod's JSON interface: drop the key, and set modules.lmod_cmd if a job has no LMOD_CMD"));
    }
    if (s.modules.shell_init != null) {
        try e.append(gpa, try gpa.dupe(u8, "modules.shell_init: removed in 0.11.0; nothing sources a file before a step: set modules.lmod_cmd if a job has no LMOD_CMD, and build_wrappers for a command that wraps one line's build"));
    }
    if (s.modules.lmod_cmd) |c| {
        if (c.len == 0) {
            try e.append(gpa, try gpa.dupe(u8, "modules.lmod_cmd: empty; name the Lmod command, or drop the key to use LMOD_CMD"));
        }
    }
    const abs_progs = [_]struct { k: []const u8, v: ?[]const u8 }{
        .{ .k = "scheduler.sbatch", .v = s.scheduler.sbatch },
        .{ .k = "scheduler.squeue", .v = s.scheduler.squeue },
        .{ .k = "scheduler.scancel", .v = s.scheduler.scancel },
        .{ .k = "admission.mmlsquota", .v = if (s.admission) |a| a.mmlsquota else null },
    };
    for (abs_progs) |p| {
        if (p.v) |path| {
            if (!std.mem.startsWith(u8, path, "/")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "{s}: not an absolute path; no program is looked up on PATH", .{p.k}));
            }
        }
    }
    if (s.install) |inst| try validateInstall(gpa, inst, &e);
    try validateBuildTypes(gpa, s, &e);
    try validateBuildWrappers(gpa, s, &e);

    if (s.rebuildOn()) |r| {
        var first_ledger: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer first_ledger.deinit(gpa);
        for (s.targets) |t| {
            if (!(t.staged orelse r.staged)) continue;
            const c = t.ledger_config orelse r.ledger_config orelse continue;
            if (first_ledger.get(c)) |other| {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}: records staged rebuilds through {s} as targets.{s} does, under the one target that file names; set ledger_config in each target", .{ t.name, c, other }));
            } else {
                try first_ledger.put(gpa, c, t.name);
            }
        }
        if (r.state_root) |sr| {
            if (std.mem.indexOf(u8, sr, "{target}") != null) {
                var trees: std.StringHashMapUnmanaged([]const u8) = .empty;
                defer {
                    var it = trees.keyIterator();
                    while (it.next()) |kp| gpa.free(kp.*);
                    trees.deinit(gpa);
                }
                for (s.targets) |t| {
                    if (!(t.staged orelse r.staged)) continue;
                    const sw = if (t.software_root) |swr|
                        try gpa.dupe(u8, std.mem.trimEnd(u8, swr, "/"))
                    else blk: {
                        const prefix = t.site_prefix orelse s.filesystems.install_root;
                        const joined = try std.fmt.allocPrint(gpa, "{s}/software", .{prefix});
                        const trimmed = try gpa.dupe(u8, std.mem.trimEnd(u8, joined, "/"));
                        gpa.free(joined);
                        break :blk trimmed;
                    };
                    if (trees.get(sw)) |other| {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "targets.{s}: takes staged rebuilds of the live tree {s} as targets.{s} does, and rebuild.state_root has {{target}}, which gives that tree two state roots and two locks; drop {{target}} from state_root or give each target its own software_root", .{ t.name, sw, other }));
                        gpa.free(sw);
                    } else {
                        try trees.put(gpa, sw, t.name);
                    }
                }
            }
        }
    }

    if (s.rebuild) |r| {
        if (r.state_root) |sr| try checkPlaceholders(gpa, "rebuild.state_root", sr, &placeholders_per_target, &e);
        if (!std.mem.eql(u8, r.backend, "auto") and
            !std.mem.eql(u8, r.backend, "bwrap") and
            !std.mem.eql(u8, r.backend, "userns") and
            !std.mem.eql(u8, r.backend, "installpath"))
        {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "rebuild.backend: expected auto, bwrap, userns or installpath, found `{s}`", .{r.backend}));
        }
    }

    if (s.logs) |l| {
        if (l.rotate) |r| {
            if (r.delete_after_days) |d| {
                if (d <= r.compress_after_days) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "logs.rotate.delete_after_days: must be greater than compress_after_days ({d}), found {d}", .{ r.compress_after_days, d }));
                }
            }
        }
    }

    if (s.caches) |c| {
        const finalize = c.finalize.len > 0;
        if (finalize and c.command != null) {
            try e.append(gpa, try gpa.dupe(u8, "caches: set `command` or `finalize`, not both"));
        }
        if (c.finalize.len > 0) {
            const p = c.finalize[0];
            if (!std.mem.startsWith(u8, p, "/") and !std.mem.startsWith(u8, p, "${")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.finalize: the program `{s}` is not an absolute path or a ${{NAME}} path", .{p}));
            }
        }
        if (c.bindings_sha256) |dig| {
            if (!isSha256(dig)) try e.append(gpa, try gpa.dupe(u8, "caches.bindings_sha256: not 64 lowercase hex digits"));
        } else if (finalize and c.bindings != null) {
            try e.append(gpa, try gpa.dupe(u8, "caches.bindings_sha256: required with finalize when bindings is set"));
        }
        var seen_ct: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_ct.deinit(gpa);
        for (c.targets) |ct| {
            if (s.findTarget(ct.target) == null) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets: `{s}` is not a target", .{ct.target}));
            }
            if ((try seen_ct.getOrPut(gpa, ct.target)).found_existing) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets: duplicate target `{s}`", .{ct.target}));
            }
            if (ct.config_sha256) |dig| {
                if (!isSha256(dig)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets `{s}`: config_sha256 is not 64 lowercase hex digits", .{ct.target}));
                }
            } else if (finalize) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets `{s}`: config_sha256 is required with finalize", .{ct.target}));
            }
            if (finalize and ct.init_module == null and c.init_module == null) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets `{s}`: no init_module, here or in [caches], for finalize", .{ct.target}));
            }
            for (ct.keep_env) |k| {
                if (!keepEnvName(k)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "caches.targets `{s}`: keep_env `{s}` is not a variable name", .{ ct.target, k }));
                }
            }
        }
    }

    if (s.sbom) |sb| {
        if (sb.enabled) {
            if (sb.lock) |p| {
                if (p.len == 0) {
                    try e.append(gpa, try gpa.dupe(u8, "sbom.lock: must name the lock file when sbom is enabled"));
                } else if (!std.mem.startsWith(u8, p, "/")) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "sbom.lock: `{s}` is not an absolute path", .{p}));
                }
            } else {
                try e.append(gpa, try gpa.dupe(u8, "sbom.lock: must name the lock file when sbom is enabled"));
            }
        }
    }

    if (s.checks) |c| {
        if (!std.mem.eql(u8, c.when, "clean") and !std.mem.eql(u8, c.when, "staged")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "checks.when: expected clean or staged, found `{s}`", .{c.when}));
        }
        if (c.command) |cmd| {
            switch (try list_mod.splitArgs(gpa, cmd)) {
                .err => |msg| {
                    defer gpa.free(msg);
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "checks.command: {s}", .{msg}));
                },
                .ok => |args| {
                    defer {
                        for (args) |a| gpa.free(a);
                        gpa.free(args);
                    }
                    if (c.enabled and args.len == 0) {
                        try e.append(gpa, try gpa.dupe(u8, "checks.command: must not be empty when checks are enabled"));
                    }
                },
            }
        }
    }

    if (s.licences) |l| {
        if (l.enabled and l.enforce) {
            if (l.groups.isEmpty() and l.below_version.isEmpty() and l.exempt.len == 0) {
                try e.append(gpa, try gpa.dupe(u8, "licences: enforce is set but no group, threshold or exemption is configured"));
            }
            const req_sw: []const []const u8 = if (l.required) |r| r.software else &.{};
            for (req_sw) |n| {
                if (!l.groups.containsKey(n) and !l.below_version.containsKey(n) and !containsStr(l.exempt, n)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.required: `{s}` has no group, threshold or exemption", .{n}));
                }
            }
        }
        for (l.evidence.entries) |ev| {
            if (ev.value.len == 0) try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.evidence.{s}: empty", .{ev.key}));
            if (!l.below_version.containsKey(ev.key)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.evidence.{s}: no below_version for `{s}`, so no version of it is exempt", .{ ev.key, ev.key }));
            }
        }
        for (l.audit_roots) |r| {
            if (!std.mem.startsWith(u8, r, "/")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.audit_roots: `{s}` is not an absolute path", .{r}));
            }
        }
        for (l.below_version.entries) |bv| {
            if (try tools_mod.parseVersion(gpa, bv.value)) |pv| {
                gpa.free(pv);
            } else {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.below_version.{s}: `{s}` is not dotted numbers", .{ bv.key, bv.value }));
            }
            if (!l.groups.containsKey(bv.key)) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.below_version.{s}: no group set for `{s}`", .{ bv.key, bv.key }));
            }
        }
        for (l.env.entries) |pe| {
            const pkey = try std.fmt.allocPrint(gpa, "licences.env.{s}", .{pe.key});
            defer gpa.free(pkey);
            try validateEnvMap(gpa, pkey, pe.value, &e);
        }
        if (!l.gids.isEmpty()) {
            if (l.apply != null) try e.append(gpa, try gpa.dupe(u8, "licences.gids: set gids or apply, not both"));
            for (l.groups.entries) |g| {
                if (!l.gids.containsKey(g.value)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.gids: no id for group `{s}` of `{s}`", .{ g.value, g.key }));
                }
            }
        }
        if (l.apply) |cmd| {
            switch (try list_mod.splitArgs(gpa, cmd)) {
                .err => |msg| {
                    defer gpa.free(msg);
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "licences.apply: {s}", .{msg}));
                },
                .ok => |args| {
                    defer {
                        for (args) |a| gpa.free(a);
                        gpa.free(args);
                    }
                    if (args.len == 0) {
                        try e.append(gpa, try gpa.dupe(u8, "licences.apply: must not be empty when set"));
                    }
                },
            }
        }
    }

    if (s.notify) |n| {
        if (n.webhook != null and n.webhook_env != null) {
            try e.append(gpa, try gpa.dupe(u8, "notify: set webhook or webhook_env, not both"));
        } else if (n.webhook == null and n.webhook_env == null and n.enabled) {
            try e.append(gpa, try gpa.dupe(u8, "notify: set webhook or webhook_env"));
        }
        if (n.webhook) |u| {
            if (checkWebhookUrl(u)) |why| {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "notify.webhook: {s}", .{why}));
            }
        }
        if (n.webhook_env) |v| {
            if (!envNameOk(v)) try e.append(gpa, try std.fmt.allocPrint(gpa, "notify.webhook_env: `{s}` is not a variable name", .{v}));
        }
        if (!std.mem.eql(u8, n.when, "always") and !std.mem.eql(u8, n.when, "problems")) {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "notify.when: expected always or problems, found `{s}`", .{n.when}));
        }
        if (n.timeout_seconds == 0) try e.append(gpa, try gpa.dupe(u8, "notify.timeout_seconds: must be at least 1"));
        if (n.curl.len == 0) try e.append(gpa, try gpa.dupe(u8, "notify.curl: must not be empty"));
    }

    if (s.watch) |w| {
        if (w.state_dir) |sd| try checkPlaceholders(gpa, "watch.state_dir", sd, &placeholders_per_target, &e);
        if (w.state_dir) |p| if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.state_dir: `{s}` is not an absolute path", .{p}));
        if (w.repository) |p| if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.repository: `{s}` is not an absolute path", .{p}));
        for (w.modules_dirs) |p| if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.modules_dirs: `{s}` is not an absolute path", .{p}));
        for (w.easyconfigs) |p| if (!std.mem.startsWith(u8, p, "/")) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.easyconfigs: `{s}` is not an absolute path", .{p}));
        if (w.abi_drift) |a| {
            if (a.enabled and a.probe.isEmpty()) {
                try e.append(gpa, try gpa.dupe(u8, "watch.abi_drift.probe: at least one field command is required when enabled"));
            }
            for (a.probe.entries) |pe| {
                if (!nameOk(pe.key)) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.probe.{s}: use letters, digits, `.`, `_` and `-`", .{pe.key}));
                switch (pe.value) {
                    .text => try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.probe.{s}: a string, a shell command line, was removed in 0.11.0; eb-pipeline runs no shell: give the program and its arguments as an array, such as [\"ldd\", \"--version\"]", .{pe.key})),
                    .argv => |v| {
                        const empty = v.len == 0 or std.mem.trim(u8, v[0], " \t\r\n").len == 0;
                        if (empty) try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.probe.{s}: command must not be empty", .{pe.key}));
                    },
                }
            }
            for (a.providers.entries) |pr| {
                if (!a.probe.containsKey(pr.key)) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.providers.{s}: no matching probe command in watch.abi_drift.probe", .{pr.key}));
                }
                if (pr.value.len == 0) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.providers.{s}: at least one easyconfig file name is required", .{pr.key}));
                }
                for (pr.value) |p| {
                    if (std.mem.indexOfScalar(u8, p, '/') != null or std.mem.trim(u8, p, " \t\r\n").len == 0) {
                        try e.append(gpa, try std.fmt.allocPrint(gpa, "watch.abi_drift.providers.{s}: `{s}` is not a file name", .{ pr.key, p }));
                    }
                }
            }
        }
    }

    if (s.easyblocks_pins) |p| try validateEasyblocks(gpa, p, &e);
    for (s.built_sources, 0..) |b, i| try validateBuiltSource(gpa, i, b, &e);
    if (s.environment) |env| try validateEnvironment(gpa, env, &e);

    if (s.closure) |c| {
        if (!std.mem.eql(u8, c.format, "tar.zst") and
            !std.mem.eql(u8, c.format, "tar.gz") and
            !std.mem.eql(u8, c.format, "tar") and
            !std.mem.eql(u8, c.format, "zst") and
            !std.mem.eql(u8, c.format, "gz"))
        {
            try e.append(gpa, try std.fmt.allocPrint(gpa, "closure.format: expected tar.zst, tar.gz or tar, found `{s}`", .{c.format}));
        }
        const cpaths = [_]struct { k: []const u8, p: ?[]const u8 }{
            .{ .k = "sign_key", .p = c.sign_key },
            .{ .k = "allowed_signers", .p = c.allowed_signers },
            .{ .k = "ledger_log", .p = c.ledger_log },
            .{ .k = "ledger_key", .p = c.ledger_key },
            .{ .k = "ledger_head", .p = c.ledger_head },
            .{ .k = "ledger_pubkey", .p = c.ledger_pubkey },
        };
        for (cpaths) |cp| {
            if (cp.p) |p| {
                if (!std.mem.startsWith(u8, p, "/")) {
                    try e.append(gpa, try std.fmt.allocPrint(gpa, "closure.{s}: `{s}` is not an absolute path", .{ cp.k, p }));
                }
            }
        }
        const any_l = c.ledger_log != null or c.ledger_key != null or c.ledger_head != null;
        const all_l = c.ledger_log != null and c.ledger_key != null and c.ledger_head != null;
        if (any_l and !all_l) {
            try e.append(gpa, try gpa.dupe(u8, "closure: ledger_log, ledger_key and ledger_head must all be set together"));
        }
    }

    if (s.inventoryOn()) |inv| {
        const od_ok = if (inv.out_dir) |od| std.mem.trim(u8, od, " \t\r\n").len > 0 else false;
        if (!od_ok) try e.append(gpa, try gpa.dupe(u8, "inventory.out_dir is required when inventory.enabled is true"));
        if (inv.scope) |sc| {
            if (!std.mem.eql(u8, sc, "arch") and !std.mem.eql(u8, sc, "noarch")) {
                try e.append(gpa, try std.fmt.allocPrint(gpa, "inventory.scope: expected `arch` or `noarch`, found `{s}`", .{sc}));
            }
        }
    }

    return e.toOwnedSlice(gpa);
}

test "parse and validate minimal site and env overrides" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\schema_version = 1
        \\kind = "site"
        \\[site]
        \\name = "w"
        \\[scheduler]
        \\kind = "local"
        \\[[targets]]
        \\name = "cpu"
        \\build_lists = ["software.list"]
        \\default = true
        \\[filesystems]
        \\scratch = "/srv/s"
        \\tmp = "/srv/s/tmp"
        \\build_path = "/srv/s/b"
        \\install_root = "/srv/sw"
        \\log_root = "/srv/logs"
        \\
    ;
    const res = try parse(arena, text);
    const s = switch (res) {
        .ok => |v| v,
        .err => |m| {
            std.debug.print("unexpected parse error: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    const errs = try validate(gpa, &s, null);
    defer {
        for (errs) |m| gpa.free(m);
        gpa.free(errs);
    }
    try std.testing.expectEqual(@as(usize, 0), errs.len);

    // Override test
    const ov_res = try parseWithOverrides(arena, text, &.{
        .{ .name = "EB_PIPELINE__FILESYSTEMS__SCRATCH", .value = "/scratch/other" },
    });
    switch (ov_res) {
        .ok => |os| try std.testing.expectEqualStrings("/scratch/other", os.filesystems.scratch),
        .err => return error.TestUnexpectedResult,
    }
}

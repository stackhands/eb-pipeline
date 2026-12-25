//! What eb-pipeline reads of EESSI for `[watch]`: the version a target's
//! module environment loads, the CVMFS revision of its repository (via
//! `zig_common.fsprofile.readCvmfsTelemetryPath`), and an identity for each
//! module in its module trees.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const resolve = @import("resolve.zig");

const Allocator = std.mem.Allocator;

pub const Probe = struct {
    version: []const u8,
    software_subdir: []const u8,
    repository: ?[]const u8 = null,
    modules_dirs: []const []const u8 = &.{},
    loaded_modules: ?[]const u8 = null,
    module_table_sha256: ?[]const u8 = null,

    pub fn fromEnv(
        a: Allocator,
        env: *const resolve.EnvMap,
        repository: ?[]const u8,
        modules_dirs_override: []const []const u8,
    ) !Probe {
        const version = getTrimmed(env, "EESSI_VERSION") orelse return error.MissingVersion;
        const subdir = getTrimmed(env, "EESSI_SOFTWARE_SUBDIR") orelse return error.MissingSubdir;

        var dirs: std.ArrayList([]const u8) = .empty;
        if (modules_dirs_override.len == 0) {
            if (getTrimmed(env, "EESSI_MODULEPATH")) |p| try dirs.append(a, try a.dupe(u8, p));
            if (getTrimmed(env, "EESSI_MODULEPATH_ACCEL")) |p| try dirs.append(a, try a.dupe(u8, p));
        } else {
            for (modules_dirs_override) |d| try dirs.append(a, try a.dupe(u8, d));
        }
        if (dirs.items.len == 0) return error.MissingModulepath;

        const repo: ?[]const u8 = if (repository) |r|
            try a.dupe(u8, r)
        else if (getTrimmed(env, "EESSI_CVMFS_REPO")) |r|
            try a.dupe(u8, r)
        else
            null;

        const loaded: ?[]const u8 = if (getTrimmed(env, "LOADEDMODULES")) |m|
            try a.dupe(u8, m)
        else
            null;

        return .{
            .version = try a.dupe(u8, version),
            .software_subdir = try a.dupe(u8, subdir),
            .repository = repo,
            .modules_dirs = try dirs.toOwnedSlice(a),
            .loaded_modules = loaded,
            .module_table_sha256 = try moduleTableSha256(a, env),
        };
    }

    pub fn fromEnvErrorMessage(err: anyerror) []const u8 {
        return switch (err) {
            error.MissingVersion => "EESSI_VERSION is unset",
            error.MissingSubdir => "EESSI_SOFTWARE_SUBDIR is unset",
            error.MissingModulepath => "EESSI_MODULEPATH is unset",
            else => @errorName(err),
        };
    }
};

fn getTrimmed(env: *const resolve.EnvMap, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len > 0) t else null;
}

/// Lmod splits the base64 text of its module table into `_ModuleTable%03d_`
/// pieces counted by `_ModuleTable_Sz_`, using the URL-safe alphabet.
pub fn moduleTableSha256(a: Allocator, env: *const resolve.EnvMap) !?[]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    if (env.get("_ModuleTable_Sz_")) |sz_str| {
        const size = std.fmt.parseInt(usize, sz_str, 10) catch return null;
        var idx: usize = 1;
        while (idx <= size) : (idx += 1) {
            var kbuf: [32]u8 = undefined;
            const key = std.fmt.bufPrint(&kbuf, "_ModuleTable{d:0>3}_", .{idx}) catch return null;
            const piece = env.get(key) orelse return null;
            try joined.appendSlice(a, piece);
        }
    } else if (env.get("_ModuleTable_")) |single| {
        try joined.appendSlice(a, single);
    } else {
        return null;
    }

    const decoder = std.base64.url_safe.Decoder;
    const dec_len = decoder.calcSizeForSlice(joined.items) catch return null;
    const decoded = try a.alloc(u8, dec_len);
    decoder.decode(decoded, joined.items) catch return null;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(decoded, &digest, .{});
    const hex = try a.alloc(u8, 64);
    const alphabet = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        hex[i * 2] = alphabet[b >> 4];
        hex[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return hex;
}

/// Parse NUL-separated `KEY=VALUE\0` environment bytes.
pub fn parseEnv0(a: Allocator, bytes: []const u8) !resolve.EnvMap {
    var map: resolve.EnvMap = .{};
    errdefer map.deinit(a);
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |kv| {
        if (kv.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try map.put(a, kv[0..eq], kv[eq + 1 ..]);
    }
    return map;
}

/// `<repository>/versions`
pub fn versionsDir(a: Allocator, repository: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ repository, "versions" });
}

pub const GenKey = struct { year: u32, month: u32 };

/// `YYYY.MM` with month 01..12.
pub fn generationName(name: []const u8) ?GenKey {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    const year_s = name[0..dot];
    const rest = name[dot + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '.') != null) return null;
    if (year_s.len != 4 or rest.len != 2) return null;
    const year = std.fmt.parseInt(u32, year_s, 10) catch return null;
    const month = std.fmt.parseInt(u32, rest, 10) catch return null;
    if (month >= 1 and month <= 12) return .{ .year = year, .month = month };
    return null;
}

/// `EESSI/YYYY.MM` -> `YYYY.MM`.
pub fn moduleGeneration(module: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, module, "EESSI/")) return null;
    const rest = module["EESSI/".len..];
    _ = generationName(rest) orelse return null;
    return rest;
}

/// Last generation in a module list.
pub fn lastInitGeneration(modules: []const []const u8) ?[]const u8 {
    var i: usize = modules.len;
    while (i > 0) {
        i -= 1;
        if (moduleGeneration(modules[i])) |g| return g;
    }
    return null;
}

/// Newest `YYYY.MM` directory under `versions` that is strictly newer than `loaded`.
pub fn newerGeneration(a: Allocator, versions: []const u8, loaded: []const u8) !?[]const u8 {
    const loaded_key = generationName(loaded) orelse return null;
    const names = eb.listDirNames(a, versions) catch |err| {
        if (err == error.NotFound) return null;
        return err;
    };

    var best_key: ?GenKey = null;
    var best_name: ?[]const u8 = null;

    for (names) |name| {
        const key = generationName(name) orelse continue;
        const full = try std.fs.path.join(a, &.{ versions, name });
        const st = zc.fsx.statAt(zc.fsx.cwd, full, true) catch continue;
        if (!st.isDir()) continue;
        if (key.year < loaded_key.year or (key.year == loaded_key.year and key.month <= loaded_key.month)) continue;
        const better = if (best_key) |bk|
            (key.year > bk.year or (key.year == bk.year and key.month > bk.month))
        else
            true;
        if (better) {
            best_key = key;
            best_name = try a.dupe(u8, name);
        }
    }
    return best_name;
}

/// CVMFS `user.revision` attribute via `zig_common.fsprofile.readCvmfsTelemetryPath`.
/// Returns an error if `repo` does not exist; returns `null` if `repo` is not CVMFS.
pub fn revision(a: Allocator, repo: []const u8) !?u64 {
    _ = try zc.fsx.statAt(zc.fsx.cwd, repo, true);
    const tel = (try zc.fsprofile.readCvmfsTelemetryPath(a, repo)) orelse return null;
    defer tel.deinit(a);
    return tel.revision;
}

pub const Module = struct {
    name: []const u8,
    root: ?[]const u8 = null,
    easyconfig: ?[]const u8 = null,
    identity: []const u8,
};

pub const ModuleMap = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        key: []const u8,
        value: Module,
    };

    pub fn get(self: *const ModuleMap, key: []const u8) ?Module {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn putIfAbsent(self: *ModuleMap, a: Allocator, key: []const u8, val: Module) !void {
        if (self.get(key) != null) return;
        try self.entries.append(a, .{ .key = key, .value = val });
    }

    pub fn sort(self: *ModuleMap) void {
        std.mem.sort(Entry, self.entries.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
        }.lt);
    }
};

/// Scan module directories in order; first directory defining a module wins.
pub fn scan(a: Allocator, dirs: []const []const u8) !ModuleMap {
    var out: ModuleMap = .{};
    for (dirs) |d| {
        const mod_names = eb.listDirNames(a, d) catch continue;
        for (mod_names) |mod_name| {
            if (mod_name.len == 0 or mod_name[0] == '.') continue;
            const mod_dir = try std.fs.path.join(a, &.{ d, mod_name });
            const files = eb.listDirNames(a, mod_dir) catch continue;
            for (files) |fname| {
                if (fname.len == 0 or fname[0] == '.') continue;
                const ver = if (std.mem.endsWith(u8, fname, ".lua"))
                    fname[0 .. fname.len - 4]
                else
                    fname;
                const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ mod_name, ver });
                if (out.get(full) != null) continue;
                const file_path = try std.fs.path.join(a, &.{ mod_dir, fname });
                if (try readModuleFile(a, file_path, full)) |m| {
                    try out.putIfAbsent(a, full, m);
                }
            }
        }
    }
    out.sort();
    return out;
}

/// Find a single module `Name/version` across `dirs`.
pub fn find(a: Allocator, dirs: []const []const u8, name: []const u8) !?Module {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
    const n = name[0..slash];
    const v = name[slash + 1 ..];
    const v_lua = try std.fmt.allocPrint(a, "{s}.lua", .{v});
    for (dirs) |d| {
        const mod_dir = try std.fs.path.join(a, &.{ d, n });
        for ([_][]const u8{ v_lua, v }) |f| {
            const p = try std.fs.path.join(a, &.{ mod_dir, f });
            if (try readModuleFile(a, p, name)) |m| return m;
        }
    }
    return null;
}

fn moduleComponent(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-', '+' => {},
        else => return false,
    };
    return true;
}

fn readModuleFile(a: Allocator, file_path: []const u8, name: []const u8) !?Module {
    const fd = zc.sys.openat(zc.fsx.cwd, file_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer zc.sys.close(fd);
    const bytes = zc.fsx.readAll(a, fd, 4 * 1024 * 1024) catch return null;
    const is_lua = std.mem.endsWith(u8, file_path, ".lua");
    if (!is_lua and !std.mem.startsWith(u8, bytes, "#%Module")) return null;

    const root = rootOf(bytes);
    var listing: [][]u8 = &.{};
    if (root) |r| {
        const eb_dir = try std.fs.path.join(a, &.{ r, "easybuild" });
        listing = eb.listDirNames(a, eb_dir) catch &.{};
    }
    std.mem.sort([]u8, listing, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    const own = blk: {
        const sl = std.mem.indexOfScalar(u8, name, '/') orelse return null;
        if (std.mem.indexOfScalarPos(u8, name, sl + 1, '/') != null) return null;
        const left = name[0..sl];
        const right = name[sl + 1 ..];
        if (!moduleComponent(left) or !moduleComponent(right)) return null;
        break :blk try std.fmt.allocPrint(a, "{s}-{s}.eb", .{ left, right });
    };

    var file_name: ?[]const u8 = null;
    for (listing) |f| {
        if (std.mem.eql(u8, f, own)) {
            file_name = f;
            break;
        }
    }

    const easyconfig: ?[]const u8 = if (root != null and file_name != null)
        try std.fmt.allocPrint(a, "{s}/easybuild/{s}", .{ root.?, file_name.? })
    else
        null;

    var h: u64 = 0xcbf2_9ce4_8422_2325;
    fnvWrite(&h, bytes);
    for (listing) |f| {
        fnvWrite(&h, &.{0});
        fnvWrite(&h, f);
    }

    return .{
        .name = try a.dupe(u8, name),
        .root = if (root) |r| try a.dupe(u8, r) else null,
        .easyconfig = easyconfig,
        .identity = try std.fmt.allocPrint(a, "fnv1a64:{x:0>16}", .{h}),
    };
}

fn fnvWrite(h: *u64, bytes: []const u8) void {
    for (bytes) |b| {
        h.* ^= b;
        h.* = h.* *% 0x0000_0100_0000_01b3;
    }
}

pub fn rootOf(text: []const u8) ?[]const u8 {
    var end: usize = text.len;
    while (end > 0) {
        var line_end = end;
        if (text[line_end - 1] == '\n') line_end -= 1;
        if (line_end > 0 and text[line_end - 1] == '\r') line_end -= 1;
        var line_start = line_end;
        while (line_start > 0 and text[line_start - 1] != '\n') line_start -= 1;
        const line = std.mem.trim(u8, text[line_start..line_end], " \t\r\n");

        if (std.mem.startsWith(u8, line, "local root")) {
            const rest = std.mem.trimStart(u8, line["local root".len..], " \t");
            if (std.mem.startsWith(u8, rest, "=")) {
                const v = std.mem.trim(u8, rest[1..], " \t");
                if (pathValue(v)) |pv| return pv;
            }
        } else if (std.mem.startsWith(u8, line, "set")) {
            const rest = std.mem.trimStart(u8, line[3..], " \t");
            if (std.mem.startsWith(u8, rest, "root")) {
                const value = rest[4..];
                if (value.len > 0 and (value[0] == ' ' or value[0] == '\t')) {
                    if (pathValue(value)) |pv| return pv;
                }
            }
        }

        if (line_start == 0) break;
        end = line_start;
    }
    return null;
}

fn pathValue(raw: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    for ([_]u8{ '"', '\'' }) |q| {
        if (text[0] == q) {
            const rest = text[1..];
            const close = std.mem.indexOfScalar(u8, rest, q) orelse return null;
            return rest[0..close];
        }
    }
    if (text[0] == '[') {
        var eq: usize = 0;
        while (1 + eq < text.len and text[1 + eq] == '=') eq += 1;
        if (1 + eq < text.len and text[1 + eq] == '[') {
            const body = text[2 + eq ..];
            var i: usize = 0;
            while (i < body.len) : (i += 1) {
                if (body[i] == ']' and i + 1 + eq < body.len) {
                    var ok = true;
                    var j: usize = 0;
                    while (j < eq) : (j += 1) {
                        if (body[i + 1 + j] != '=') {
                            ok = false;
                            break;
                        }
                    }
                    if (ok and body[i + 1 + eq] == ']') return body[0..i];
                }
            }
            return null;
        }
    }
    var sp: usize = 0;
    while (sp < text.len and text[sp] != ' ' and text[sp] != '\t') sp += 1;
    return if (sp > 0) text[0..sp] else null;
}

test "generationName and moduleGeneration" {
    const g = generationName("2023.06").?;
    try std.testing.expectEqual(@as(u32, 2023), g.year);
    try std.testing.expectEqual(@as(u32, 6), g.month);
    try std.testing.expect(generationName("2023.00") == null);
    try std.testing.expect(generationName("2023.13") == null);
    try std.testing.expect(generationName("2023.6") == null);
    try std.testing.expectEqualStrings("2025.06", moduleGeneration("EESSI/2025.06").?);
    try std.testing.expect(moduleGeneration("EESSI/dev") == null);
}

test "rootOf lua and tcl" {
    try std.testing.expectEqualStrings("/opt/foo/1.0", rootOf("local root = \"/opt/foo/1.0\"\n").?);
    try std.testing.expectEqualStrings("/opt/bar/2.0", rootOf("local root = [=[/opt/bar/2.0]=]\n").?);
    try std.testing.expectEqualStrings("/opt/tcl/3.0", rootOf("set root /opt/tcl/3.0\n").?);
}

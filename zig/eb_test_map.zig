//! `eb-test-map`: name the tests that cover the easyconfigs in a build list
//! (parity port of `src/bin/eb-test-map.rs`).
const std = @import("std");
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const easystack = @import("easystack");

const Allocator = std.mem.Allocator;

const help_text = @embedFile("eb_test_map_help");

const default_toolchains = [_][]const u8{
    "GCC",
    "GCCcore",
    "foss",
    "gfbf",
    "gomkl",
    "gompi",
    "iimpi",
    "intel",
    "intel-compilers",
};

const OutputFormat = enum {
    plain,
    reframe,
    eessi_modules,
};

const Args = struct {
    map: ?[]const u8 = null,
    list_path: ?[]const u8 = null,
    result_path: ?[]const u8 = null,
    extra_toolchains: std.StringHashMapUnmanaged(void) = .empty,
    allow_unmapped: bool = false,
    include_resumed: bool = false,
    format: OutputFormat = .plain,
};

const MapRow = struct {
    software: []const u8,
    test_name: []const u8,
};

const Stem = struct {
    file: []const u8,
    name: []u8,
    version: []u8,
};

const RunResult = union(enum) {
    exit: u8,
    err: []u8,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const env_map = zc.env.Env.fromEnvp(init.environ.block.slice.ptr);
    const argv = init.args.toSlice(gpa) catch {
        eb.logLine("eb-test-map: out of memory");
        return eb.usage_exit;
    };

    const res = run(gpa, argv[1..], env_map) catch |err| {
        eb.logPrint("eb-test-map: {s}", .{@errorName(err)});
        return eb.usage_exit;
    };
    return switch (res) {
        .exit => |code| code,
        .err => |msg| blk: {
            eb.logPrint("eb-test-map: {s}", .{msg});
            break :blk eb.usage_exit;
        },
    };
}

fn run(gpa: Allocator, raw_args: []const []const u8, env_map: zc.env.Env) !RunResult {
    const parsed = switch (try parseArgs(gpa, raw_args, env_map)) {
        .ok => |a| a,
        .exit => |code| return .{ .exit = code },
        .err => |msg| return .{ .err = msg },
    };
    return switch (parsed.format) {
        .eessi_modules => runEessiModules(gpa, &parsed),
        .plain, .reframe => runTextNames(gpa, &parsed),
    };
}

const ParseArgsResult = union(enum) {
    ok: Args,
    exit: u8,
    err: []u8,
};

fn parseArgs(gpa: Allocator, raw_args: []const []const u8, env_map: zc.env.Env) !ParseArgsResult {
    var args: Args = .{};
    var format_set: ?OutputFormat = null;
    var idx: usize = 0;

    while (idx < raw_args.len) {
        const raw = raw_args[idx];
        idx += 1;

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (fv.value.len == 0) {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{fv.flag}) };
            }
            if (std.mem.eql(u8, fv.flag, "--map")) {
                if (args.map != null) return .{ .err = try gpa.dupe(u8, "--map was given twice") };
                args.map = fv.value;
                continue;
            } else if (std.mem.eql(u8, fv.flag, "--list")) {
                if (args.list_path != null) return .{ .err = try gpa.dupe(u8, "--list was given twice") };
                args.list_path = fv.value;
                continue;
            } else if (std.mem.eql(u8, fv.flag, "--result")) {
                if (args.result_path != null) return .{ .err = try gpa.dupe(u8, "--result was given twice") };
                args.result_path = fv.value;
                continue;
            } else if (std.mem.eql(u8, fv.flag, "--toolchain")) {
                const s = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try args.extra_toolchains.put(gpa, s, {});
                continue;
            } else if (std.mem.eql(u8, fv.flag, "--format")) {
                const s = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                const f = parseFormat(s) orelse return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "unknown --format `{s}`; expected `text`, `reframe`, or `eessi-modules`",
                    .{s},
                ) };
                if (format_set != null) return .{ .err = try gpa.dupe(u8, "--format was given twice") };
                format_set = f;
                continue;
            }
        }

        const word = switch (try eb.osToString(gpa, raw)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };

        if (std.mem.eql(u8, word, "-h") or std.mem.eql(u8, word, "--help")) {
            if (try eb.writeStdoutChecked(gpa, help_text)) |err_msg| return .{ .err = err_msg };
            return .{ .exit = 0 };
        }
        if (std.mem.eql(u8, word, "-V") or std.mem.eql(u8, word, "--version")) {
            const ver = try std.fmt.allocPrint(gpa, "eb-test-map {s}\n", .{build_options.version});
            if (try eb.writeStdoutChecked(gpa, ver)) |err_msg| return .{ .err = err_msg };
            return .{ .exit = 0 };
        }
        if (std.mem.eql(u8, word, "--allow-unmapped")) {
            args.allow_unmapped = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--include-resumed")) {
            args.include_resumed = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--map") or
            std.mem.eql(u8, word, "--list") or
            std.mem.eql(u8, word, "--result") or
            std.mem.eql(u8, word, "--toolchain") or
            std.mem.eql(u8, word, "--format"))
        {
            const val = eb.separateOsValue(raw_args, &idx) orelse {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{word}) };
            };
            if (std.mem.eql(u8, word, "--map")) {
                if (args.map != null) return .{ .err = try gpa.dupe(u8, "--map was given twice") };
                args.map = val;
            } else if (std.mem.eql(u8, word, "--list")) {
                if (args.list_path != null) return .{ .err = try gpa.dupe(u8, "--list was given twice") };
                args.list_path = val;
            } else if (std.mem.eql(u8, word, "--result")) {
                if (args.result_path != null) return .{ .err = try gpa.dupe(u8, "--result was given twice") };
                args.result_path = val;
            } else if (std.mem.eql(u8, word, "--toolchain")) {
                const s = switch (try eb.osToString(gpa, val)) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try args.extra_toolchains.put(gpa, s, {});
            } else if (std.mem.eql(u8, word, "--format")) {
                const s = switch (try eb.osToString(gpa, val)) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                const f = parseFormat(s) orelse return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "unknown --format `{s}`; expected `text`, `reframe`, or `eessi-modules`",
                    .{s},
                ) };
                if (format_set != null) return .{ .err = try gpa.dupe(u8, "--format was given twice") };
                format_set = f;
            }
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
    }

    if (args.list_path == null and args.result_path == null) {
        args.result_path = eb.envValue(env_map, "EB_PIPELINE_RESULT");
        if (args.result_path == null) {
            args.list_path = eb.envValue(env_map, "EB_PIPELINE_LIST");
        }
    }
    args.format = format_set orelse .plain;

    if (args.list_path != null and args.result_path != null) {
        return .{ .err = try gpa.dupe(u8, "pass either --list or --result, not both") };
    }
    if (args.list_path == null and args.result_path == null) {
        return .{ .err = try gpa.dupe(u8, "--list or --result is required") };
    }
    if (args.format != .eessi_modules and args.map == null) {
        return .{ .err = try gpa.dupe(u8, "--map is required") };
    }
    if (args.include_resumed and args.result_path == null) {
        return .{ .err = try gpa.dupe(u8, "--include-resumed requires --result") };
    }
    return .{ .ok = args };
}

fn parseFormat(value: []const u8) ?OutputFormat {
    if (std.mem.eql(u8, value, "text")) return .plain;
    if (std.mem.eql(u8, value, "reframe")) return .reframe;
    if (std.mem.eql(u8, value, "eessi-modules")) return .eessi_modules;
    return null;
}

fn runTextNames(gpa: Allocator, args: *const Args) !RunResult {
    const map_path = args.map orelse return .{ .err = try gpa.dupe(u8, "--map is required") };
    const rows = switch (try readMap(gpa, map_path)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    const paths = switch (try easyconfigPaths(gpa, args)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };

    var tests_set: std.StringHashMapUnmanaged(void) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;

    for (paths) |p| {
        const stem = switch (try splitStem(gpa, p, &args.extra_toolchains)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        if (isToolchain(stem.name, &args.extra_toolchains)) continue;

        var matched = false;
        for (rows) |row| {
            if (std.mem.eql(u8, row.software, stem.name)) {
                try tests_set.put(gpa, row.test_name, {});
                matched = true;
            }
        }
        if (!matched) {
            try missing.append(gpa, stem.name);
        }
    }

    const shown_map = try eb.displayLossy(gpa, map_path);
    if (missing.items.len > 0 and !args.allow_unmapped) {
        for (missing.items) |name| {
            eb.logPrint("eb-test-map: {s} has no test in {s}", .{ name, shown_map });
        }
        return .{ .exit = eb.usage_exit };
    }
    if (args.allow_unmapped) {
        for (missing.items) |name| {
            eb.logPrint("eb-test-map: {s} has no test in {s}; allowed", .{ name, shown_map });
        }
    }

    var sorted_tests: std.ArrayList([]const u8) = .empty;
    var it = tests_set.keyIterator();
    while (it.next()) |k| try sorted_tests.append(gpa, k.*);
    std.mem.sort([]const u8, sorted_tests.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var out: std.ArrayList(u8) = .empty;
    for (sorted_tests.items) |t| {
        switch (args.format) {
            .plain => {
                try out.appendSlice(gpa, t);
                try out.append(gpa, '\n');
            },
            .reframe => {
                const escaped = try escapeRegexLiteral(gpa, t);
                try out.print(gpa, "-n ^{s}$\n", .{escaped});
            },
            .eessi_modules => unreachable,
        }
    }
    if (try eb.writeStdoutChecked(gpa, out.items)) |err_msg| return .{ .err = err_msg };
    return .{ .exit = 0 };
}

fn runEessiModules(gpa: Allocator, args: *const Args) !RunResult {
    const paths = switch (try easyconfigPaths(gpa, args)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };

    var modules_set: std.StringHashMapUnmanaged(void) = .empty;
    for (paths, 0..) |line, idx| {
        const stem = switch (try splitStem(gpa, line, &args.extra_toolchains)) {
            .ok => |s| s,
            .err => |e| return .{ .err = try std.fmt.allocPrint(gpa, "list line {d}: {s}", .{ idx + 1, e }) },
        };
        if (isToolchain(stem.name, &args.extra_toolchains)) continue;

        const coord = switch (try moduleCoordFromStem(gpa, &stem)) {
            .ok => |c| c,
            .err => |e| return .{ .err = try std.fmt.allocPrint(gpa, "list line {d}: {s}", .{ idx + 1, e }) },
        };
        try modules_set.put(gpa, coord, {});
    }

    if (modules_set.count() == 0) {
        return .{ .exit = 0 };
    }

    var sorted: std.ArrayList([]const u8) = .empty;
    var it = modules_set.keyIterator();
    while (it.next()) |k| try sorted.append(gpa, k.*);
    std.mem.sort([]const u8, sorted.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    const joined = try std.mem.join(gpa, ",", sorted.items);
    const out_line = try std.fmt.allocPrint(gpa, "--setvar modules={s}\n", .{joined});
    if (try eb.writeStdoutChecked(gpa, out_line)) |err_msg| return .{ .err = err_msg };
    return .{ .exit = 0 };
}

const StringsRes = union(enum) {
    ok: [][]const u8,
    err: []u8,
};

fn easyconfigPaths(gpa: Allocator, args: *const Args) !StringsRes {
    if (args.list_path) |p| return easyconfigsFromList(gpa, p);
    if (args.result_path) |p| return easyconfigsFromResult(gpa, p, args.include_resumed);
    unreachable;
}

fn easyconfigsFromList(gpa: Allocator, path: []const u8) !StringsRes {
    if (easystack.isEasystack(path)) {
        const lines = switch (try easystack.read(gpa, path)) {
            .ok => |l| l,
            .err => |e| return .{ .err = e },
        };
        var out = try gpa.alloc([]const u8, lines.len);
        for (lines, 0..) |line, i| out[i] = line.easyconfig;
        return .{ .ok = out };
    }

    const shown = try eb.displayLossy(gpa, path);
    const text = eb.readTextFile(gpa, path, 64 << 20) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail }) };
    };
    const lines = switch (try list_mod.parseList(gpa, text)) {
        .ok => |l| l,
        .err => |e| return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ shown, e }) },
    };
    var out = try gpa.alloc([]const u8, lines.len);
    for (lines, 0..) |line, i| out[i] = line.easyconfig;
    return .{ .ok = out };
}

fn easyconfigsFromResult(gpa: Allocator, path: []const u8, include_resumed: bool) !StringsRes {
    const shown = try eb.displayLossy(gpa, path);
    const text = eb.readTextFile(gpa, path, 64 << 20) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail }) };
    };

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot parse {s}: {s}", .{ shown, @errorName(err) }) };
    };

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return .{ .err = try gpa.dupe(u8, "result must be a JSON object") },
    };
    const kind = switch (try reqStr(gpa, obj, "kind", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "expected kind `result`, found `{s}`", .{kind}) };
    }

    if (obj.get("schema_version")) |sv| {
        if (eb.jsonAsU64(sv) != 1) {
            return .{ .err = try gpa.dupe(u8, "schema_version must be 1") };
        }
    } else {
        return .{ .err = try gpa.dupe(u8, "missing `schema_version`") };
    }

    const lines_arr = if (obj.get("lines")) |lv| switch (lv) {
        .array => |a| a.items,
        else => return .{ .err = try gpa.dupe(u8, "`lines` must be an array") },
    } else return .{ .err = try gpa.dupe(u8, "missing `lines`") };

    var names: std.ArrayList([]const u8) = .empty;
    for (lines_arr, 0..) |item, i| {
        const what = try std.fmt.allocPrint(gpa, "lines[{d}]", .{i});
        const line_obj = switch (item) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be a JSON object", .{what}) },
        };
        const status = switch (try reqStr(gpa, line_obj, "status", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        const resumed = include_resumed and
            std.mem.eql(u8, status, "skipped") and
            blk: {
                const nv = line_obj.get("note") orelse break :blk false;
                if (nv != .string) break :blk false;
                break :blk std.mem.startsWith(u8, nv.string, "resumed:");
            };
        if (std.mem.eql(u8, status, "success") or resumed) {
            const ec = switch (try reqStr(gpa, line_obj, "easyconfig", what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            try names.append(gpa, ec);
        }
    }
    return .{ .ok = try names.toOwnedSlice(gpa) };
}

const StrRes = union(enum) {
    ok: []const u8,
    err: []u8,
};

fn reqStr(gpa: Allocator, obj: std.json.ObjectMap, key: []const u8, what: []const u8) Allocator.Error!StrRes {
    const val = obj.get(key) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is missing `{s}`", .{ what, key }) };
    };
    return switch (val) {
        .string => |s| .{ .ok = s },
        else => .{ .err = try std.fmt.allocPrint(gpa, "{s}.{s} must be a string", .{ what, key }) },
    };
}

const MapRes = union(enum) {
    ok: []MapRow,
    err: []u8,
};

fn readMap(gpa: Allocator, path: []const u8) !MapRes {
    const shown = try eb.displayLossy(gpa, path);
    const text = eb.readTextFile(gpa, path, 64 << 20) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail }) };
    };
    return parseMap(gpa, text);
}

fn parseMap(gpa: Allocator, text: []const u8) Allocator.Error!MapRes {
    var rows: std.ArrayList(MapRow) = .empty;
    var start: usize = 0;
    var line_no: usize = 0;
    while (start < text.len) {
        line_no += 1;
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        var raw = text[start..nl];
        if (raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];
        start = if (nl < text.len) nl + 1 else text.len;

        const trimmed = list_mod.trimUnicode(raw);
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var fields: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < trimmed.len) {
            while (i < trimmed.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(trimmed[i]) catch 1;
                const end = @min(i + seq_len, trimmed.len);
                const cp: u21 = if (seq_len == end - i) (std.unicode.utf8Decode(trimmed[i..end]) catch trimmed[i]) else trimmed[i];
                if (!list_mod.isUnicodeWhitespace(cp)) break;
                i = end;
            }
            if (i >= trimmed.len) break;
            const tok_start = i;
            while (i < trimmed.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(trimmed[i]) catch 1;
                const end = @min(i + seq_len, trimmed.len);
                const cp: u21 = if (seq_len == end - i) (std.unicode.utf8Decode(trimmed[i..end]) catch trimmed[i]) else trimmed[i];
                if (list_mod.isUnicodeWhitespace(cp)) break;
                i = end;
            }
            try fields.append(gpa, trimmed[tok_start..i]);
        }

        if (fields.items.len == 0) continue;
        const software = fields.items[0];
        if (fields.items.len == 1) {
            return .{ .err = try std.fmt.allocPrint(gpa, "map line {d}: {s} has no test name", .{ line_no, software }) };
        }
        if (fields.items.len > 2) {
            return .{ .err = try std.fmt.allocPrint(
                gpa,
                "map line {d}: {s} has more than one test name; use another line",
                .{ line_no, software },
            ) };
        }
        try rows.append(gpa, .{
            .software = software,
            .test_name = fields.items[1],
        });
    }
    return .{ .ok = try rows.toOwnedSlice(gpa) };
}

fn rustFileName(path: []const u8) ?[]const u8 {
    // Strip trailing slashes (matches Rust Path::file_name).
    var s = path;
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (s.len == 0) return null;
    const base = if (std.mem.lastIndexOfScalar(u8, s, '/')) |idx| s[idx + 1 ..] else s;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
    return base;
}

const StemRes = union(enum) {
    ok: Stem,
    err: []u8,
};

fn toolchainWidth(parts: []const []const u8, at: usize, name: []const u8) ?usize {
    var rest = name;
    var idx = at;
    var width: usize = 0;
    while (rest.len > 0) {
        if (idx >= parts.len) return null;
        const cut = std.mem.indexOfScalar(u8, rest, '-') orelse rest.len;
        if (!std.mem.eql(u8, parts[idx], rest[0..cut])) return null;
        idx += 1;
        width += 1;
        rest = if (cut == rest.len) "" else rest[cut + 1 ..];
    }
    return if (width == 0) null else width;
}

fn longestToolchain(parts: []const []const u8, extra: *const std.StringHashMapUnmanaged(void)) ?usize {
    var at: usize = 1;
    while (at < parts.len) : (at += 1) {
        for (default_toolchains) |tc| if (toolchainWidth(parts, at, tc) != null) return at;
        var it = extra.keyIterator();
        while (it.next()) |k| if (toolchainWidth(parts, at, k.*) != null) return at;
    }
    return null;
}

fn looksLikeVersion(part: []const u8) bool {
    if (part.len == 0) return false;
    if (std.ascii.isDigit(part[0])) return true;
    if ((part[0] == 'v' or part[0] == 'V') and part.len > 1 and std.ascii.isDigit(part[1])) return true;
    return false;
}

fn appendJoined(gpa: Allocator, out: *std.ArrayList(u8), parts: []const []const u8) Allocator.Error!void {
    for (parts, 0..) |p, i| {
        if (i > 0) try out.append(gpa, '-');
        try out.appendSlice(gpa, p);
    }
}

fn splitStem(gpa: Allocator, line: []const u8, extra: *const std.StringHashMapUnmanaged(void)) Allocator.Error!StemRes {
    const trimmed = list_mod.trimUnicode(line);
    const file = rustFileName(trimmed) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{line}) };
    };
    if (!std.mem.endsWith(u8, file, ".eb")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
    }
    const stem = file[0 .. file.len - 3];
    if (stem.len == 0 or std.mem.indexOfScalar(u8, stem, '/') != null) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
    }

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, stem, '-');
    while (it.next()) |part| {
        if (part.len == 0) {
            return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
        }
        try parts.append(gpa, part);
    }
    if (parts.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
    }

    const tc = longestToolchain(parts.items, extra);
    const remainder_end = tc orelse parts.items.len;
    var ver_at: usize = remainder_end;
    if (remainder_end >= 2 and looksLikeVersion(parts.items[remainder_end - 1])) {
        ver_at = remainder_end - 1;
    } else if (tc != null) {
        ver_at = remainder_end;
    }
    if (ver_at == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
    }

    var name: std.ArrayList(u8) = .empty;
    errdefer name.deinit(gpa);
    var version: std.ArrayList(u8) = .empty;
    errdefer version.deinit(gpa);
    try appendJoined(gpa, &name, parts.items[0..ver_at]);
    if (ver_at < parts.items.len) try appendJoined(gpa, &version, parts.items[ver_at..]);
    if (name.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not an easyconfig", .{file}) };
    }
    return .{ .ok = .{
        .file = file,
        .name = try name.toOwnedSlice(gpa),
        .version = try version.toOwnedSlice(gpa),
    } };
}

fn containsCommaOrWhitespace(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == ',') return true;
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + seq_len, s.len);
        const cp: u21 = if (seq_len == end - i) (std.unicode.utf8Decode(s[i..end]) catch s[i]) else s[i];
        if (list_mod.isUnicodeWhitespace(cp)) return true;
        i = end;
    }
    return false;
}

const CoordRes = union(enum) {
    ok: []u8,
    err: []u8,
};

fn moduleCoordFromStem(gpa: Allocator, stem: *const Stem) Allocator.Error!CoordRes {
    if (stem.version.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` has no version", .{stem.file}) };
    }
    if (containsCommaOrWhitespace(stem.name) or containsCommaOrWhitespace(stem.version)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` has a comma or a space in its module name", .{stem.file}) };
    }
    return .{ .ok = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ stem.name, stem.version }) };
}

fn isToolchain(name: []const u8, extra: *const std.StringHashMapUnmanaged(void)) bool {
    for (default_toolchains) |tc| {
        if (std.mem.eql(u8, name, tc)) return true;
    }
    return extra.contains(name);
}

fn escapeRegexLiteral(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '\\', '.', '^', '$', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}' => {
                try out.append(gpa, '\\');
                try out.append(gpa, c);
            },
            else => try out.append(gpa, c),
        }
    }
    return out.toOwnedSlice(gpa);
}

test "splitStem and moduleCoordFromStem match easyconfig parsing rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var extra: std.StringHashMapUnmanaged(void) = .empty;
    const s1 = (try splitStem(gpa, "/lists/Python-3.11.5-GCCcore-12.3.0.eb", &extra)).ok;
    try std.testing.expectEqualStrings("Python", s1.name);
    try std.testing.expectEqualStrings("3.11.5-GCCcore-12.3.0", s1.version);
    const c1 = (try moduleCoordFromStem(gpa, &s1)).ok;
    try std.testing.expectEqualStrings("Python/3.11.5-GCCcore-12.3.0", c1);

    const s2 = (try splitStem(gpa, "Foo-bar.eb", &extra)).ok;
    switch (try moduleCoordFromStem(gpa, &s2)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "no version") != null),
    }

    const s3 = (try splitStem(gpa, "Foo-1,2.eb", &extra)).ok;
    const foam = (try splitStem(gpa, "OpenFOAM-" ++ "v2312-foss-2023a.eb", &extra)).ok;
    try std.testing.expectEqualStrings("OpenFOAM", foam.name);
    try std.testing.expectEqualStrings("v2312-foss-2023a", foam.version);
    const ti = (try splitStem(gpa, "4ti2-1.6.10-foss-2023a.eb", &extra)).ok;
    try std.testing.expectEqualStrings("4ti2", ti.name);
    try std.testing.expectEqualStrings("1.6.10-foss-2023a", ti.version);
    switch (try moduleCoordFromStem(gpa, &s3)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "comma or a space") != null),
    }
}

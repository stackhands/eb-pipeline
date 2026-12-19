//! Write a JUnit XML report from `eb-pipeline run --result` files
//! (parity port of `src/bin/eb-junit.rs`).
const std = @import("std");
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const env_mod = zc.env;

const Allocator = std.mem.Allocator;
const help_text: []const u8 = @embedFile("eb_junit_help");

const Prop = struct {
    name: []const u8,
    value: []const u8,
};

const Body = struct {
    skipped: bool,
    type_attr: []const u8,
    message: []const u8,
    lines: []const Prop,
};

const Case = struct {
    name: []const u8,
    file: ?[]const u8,
    time_ms: ?u64,
    body: ?Body,
};

const Suite = struct {
    name: []const u8,
    class: []const u8,
    hostname: []const u8,
    timestamp: ?[]const u8,
    time_ms: u64,
    props: std.ArrayList(Prop),
    cases: []Case,
};

const Args = struct {
    results: [][]const u8,
    reframe_reports: [][]const u8,
    properties: []Prop,
    out: ?[]const u8,
    fail_on_failure: bool,

    fn deinit(self: *Args, gpa: Allocator) void {
        gpa.free(self.results);
        gpa.free(self.reframe_reports);
        gpa.free(self.properties);
    }
};

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const argv = init.args.toSlice(gpa) catch {
        eb.logLine("eb-junit: out of memory");
        return eb.usage_exit;
    };
    defer gpa.free(argv);

    const env_map = env_mod.Env.fromEnvp(init.environ.block.slice.ptr);

    return runMain(gpa, argv[1..], env_map) catch |err| {
        eb.logPrint("eb-junit: internal error: {s}", .{@errorName(err)});
        return eb.usage_exit;
    };
}

fn failMsg(msg: []const u8) u8 {
    eb.logPrint("eb-junit: {s}", .{msg});
    return eb.usage_exit;
}

fn propLess(_: void, a: Prop, b: Prop) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

const ParseOutcome = union(enum) {
    ok: Args,
    early_exit: u8,
    err: []u8,
};

fn isValueFlag(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "--result") or
        std.mem.eql(u8, flag, "--reframe-report") or
        std.mem.eql(u8, flag, "--property") or
        std.mem.eql(u8, flag, "--out");
}

fn parseArgs(gpa: Allocator, words: []const []const u8, env_map: env_mod.Env) !ParseOutcome {
    var results: std.ArrayList([]const u8) = .empty;
    errdefer results.deinit(gpa);
    var reframe_reports: std.ArrayList([]const u8) = .empty;
    errdefer reframe_reports.deinit(gpa);
    var prop_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer prop_map.deinit(gpa);
    var out: ?[]const u8 = null;
    var fail_on_failure = false;

    var idx: usize = 0;
    while (idx < words.len) {
        const raw = words[idx];
        idx += 1;

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (isValueFlag(fv.flag)) {
                if (fv.value.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{fv.flag}) };
                }
                if (try assignFlag(gpa, fv.flag, fv.value, &results, &reframe_reports, &prop_map, &out)) |err_msg| {
                    return .{ .err = err_msg };
                }
                continue;
            }
        }

        const word = switch (try eb.osToString(gpa, raw)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };

        if (std.mem.eql(u8, word, "-h") or std.mem.eql(u8, word, "--help")) {
            if (try eb.writeStdoutChecked(gpa, help_text)) |err_msg| {
                return .{ .err = err_msg };
            }
            return .{ .early_exit = 0 };
        }
        if (std.mem.eql(u8, word, "-V") or std.mem.eql(u8, word, "--version")) {
            const ver = "eb-junit " ++ build_options.version ++ "\n";
            if (try eb.writeStdoutChecked(gpa, ver)) |err_msg| {
                return .{ .err = err_msg };
            }
            return .{ .early_exit = 0 };
        }
        if (std.mem.eql(u8, word, "--fail-on-failure")) {
            fail_on_failure = true;
            continue;
        }
        if (isValueFlag(word)) {
            const val = eb.separateOsValue(words, &idx) orelse {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{word}) };
            };
            if (try assignFlag(gpa, word, val, &results, &reframe_reports, &prop_map, &out)) |err_msg| {
                return .{ .err = err_msg };
            }
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
    }

    if (results.items.len == 0 and reframe_reports.items.len == 0) {
        if (eb.envValue(env_map, "EB_PIPELINE_RESULT")) |env_res| {
            try results.append(gpa, env_res);
        }
    }
    if (results.items.len == 0 and reframe_reports.items.len == 0) {
        return .{ .err = try gpa.dupe(u8, "--result or --reframe-report is required") };
    }

    var props: std.ArrayList(Prop) = .empty;
    errdefer props.deinit(gpa);
    var pit = prop_map.iterator();
    while (pit.next()) |entry| {
        try props.append(gpa, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
    }
    std.mem.sort(Prop, props.items, {}, propLess);

    return .{ .ok = .{
        .results = try results.toOwnedSlice(gpa),
        .reframe_reports = try reframe_reports.toOwnedSlice(gpa),
        .properties = try props.toOwnedSlice(gpa),
        .out = out,
        .fail_on_failure = fail_on_failure,
    } };
}

fn assignFlag(
    gpa: Allocator,
    flag: []const u8,
    value: []const u8,
    results: *std.ArrayList([]const u8),
    reframe_reports: *std.ArrayList([]const u8),
    prop_map: *std.StringHashMapUnmanaged([]const u8),
    out: *?[]const u8,
) !?[]u8 {
    if (std.mem.eql(u8, flag, "--result")) {
        try results.append(gpa, value);
        return null;
    }
    if (std.mem.eql(u8, flag, "--reframe-report")) {
        try reframe_reports.append(gpa, value);
        return null;
    }
    if (std.mem.eql(u8, flag, "--property")) {
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse {
            return try gpa.dupe(u8, "--property expects NAME=VALUE");
        };
        const name = s[0..eq];
        const val = s[eq + 1 ..];
        if (name.len == 0) {
            return try gpa.dupe(u8, "--property name must not be empty");
        }
        try prop_map.put(gpa, name, val);
        return null;
    }
    if (std.mem.eql(u8, flag, "--out")) {
        if (out.* != null) return try gpa.dupe(u8, "--out given twice");
        out.* = value;
        return null;
    }
    unreachable;
}

const LoadedDoc = struct {
    label: []u8,
    bytes: []u8,
    parsed: std.json.Parsed(std.json.Value),
};

fn freeDocs(gpa: Allocator, docs: []LoadedDoc) void {
    for (docs) |*d| {
        d.parsed.deinit();
        gpa.free(d.bytes);
        gpa.free(d.label);
    }
    gpa.free(docs);
}

fn runMain(gpa: Allocator, words: []const []const u8, env_map: env_mod.Env) !u8 {
    var args = switch (try parseArgs(gpa, words, env_map)) {
        .ok => |a| a,
        .early_exit => |code| return code,
        .err => |msg| {
            defer gpa.free(msg);
            return failMsg(msg);
        },
    };
    defer args.deinit(gpa);

    var alias_inputs: std.ArrayList(eb.NamedInput) = .empty;
    defer alias_inputs.deinit(gpa);
    for (args.results) |p| try alias_inputs.append(gpa, .{ .option = "--result", .path = p });
    for (args.reframe_reports) |p| try alias_inputs.append(gpa, .{ .option = "--reframe-report", .path = p });
    if (try eb.refuseOutputAlias(gpa, "--out", args.out, alias_inputs.items)) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }

    var labeled: std.ArrayList(LoadedDoc) = .empty;
    defer {
        for (labeled.items) |*d| {
            d.parsed.deinit();
            gpa.free(d.bytes);
            gpa.free(d.label);
        }
        labeled.deinit(gpa);
    }
    for (args.results) |path| {
        const doc = switch (try eb.readJsonOutput(gpa, path, "eb-pipeline run")) {
            .ok => |v| v,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        };
        const label = try eb.displayLossy(gpa, path);
        try labeled.append(gpa, .{ .label = label, .bytes = doc.bytes, .parsed = doc.parsed });
    }

    var reframe: std.ArrayList(LoadedDoc) = .empty;
    defer {
        for (reframe.items) |*d| {
            d.parsed.deinit();
            gpa.free(d.bytes);
            gpa.free(d.label);
        }
        reframe.deinit(gpa);
    }
    for (args.reframe_reports) |path| {
        const doc = switch (try eb.readJsonOutput(gpa, path, "ReFrame")) {
            .ok => |v| v,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        };
        const label = try eb.displayLossy(gpa, path);
        try reframe.append(gpa, .{ .label = label, .bytes = doc.bytes, .parsed = doc.parsed });
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rendered = switch (try renderLabeledCounted(arena, labeled.items, reframe.items, args.properties)) {
        .ok => |r| r,
        .err => |msg| return failMsg(msg),
    };

    if (args.out) |out_path| {
        if (!std.mem.eql(u8, out_path, "-")) {
            if (try eb.writeAtomic(gpa, out_path, rendered.report)) |err_msg| {
                defer gpa.free(err_msg);
                const shown = try eb.displayLossy(gpa, out_path);
                defer gpa.free(shown);
                const full = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ shown, err_msg });
                defer gpa.free(full);
                return failMsg(full);
            }
            return if (args.fail_on_failure and rendered.failures > 0) 1 else 0;
        }
    }

    if (try eb.writeStdoutChecked(gpa, rendered.report)) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }
    return if (args.fail_on_failure and rendered.failures > 0) 1 else 0;
}

const RenderResult = union(enum) {
    ok: struct { report: []u8, failures: usize },
    err: []u8,
};

fn renderLabeledCounted(
    arena: Allocator,
    items: []const LoadedDoc,
    reframe_reports: []const LoadedDoc,
    properties: []const Prop,
) !RenderResult {
    var suites: std.ArrayList(Suite) = .empty;
    for (items) |doc| {
        switch (try parseSuite(arena, doc.parsed.value)) {
            .ok => |s| try suites.append(arena, s),
            .err => |e| return .{ .err = try std.fmt.allocPrint(arena, "{s}: {s}", .{ doc.label, e }) },
        }
    }
    for (reframe_reports) |doc| {
        switch (try parseReframeReport(arena, doc.parsed.value, doc.label)) {
            .ok => |parsed_suites| {
                for (parsed_suites) |s| try suites.append(arena, s);
            },
            .err => |e| return .{ .err = try std.fmt.allocPrint(arena, "{s}: {s}", .{ doc.label, e }) },
        }
    }

    for (suites.items) |*suite| {
        for (properties) |prop| {
            var replaced = false;
            for (suite.props.items) |*existing| {
                if (std.mem.eql(u8, existing.name, prop.name)) {
                    existing.value = prop.value;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                try suite.props.append(arena, prop);
            }
        }
    }

    const failures = failureCount(suites.items);
    const doc_text = try formatDocument(arena, suites.items);
    return .{ .ok = .{ .report = doc_text, .failures = failures } };
}

fn parseReframeReport(
    arena: Allocator,
    value: std.json.Value,
    label: []const u8,
) !union(enum) { ok: []Suite, err: []u8 } {
    const obj = switch (value) {
        .object => |o| o,
        else => return .{ .err = try arena.dupe(u8, "reframe report must be a JSON object") },
    };

    var single_run = [_]std.json.Value{value};
    const runs: []const std.json.Value = if (obj.get("runs")) |v| switch (v) {
        .array => |arr| arr.items,
        else => return .{ .err = try arena.dupe(u8, "`runs` must be an array") },
    } else if (obj.get("testcases") != null)
        single_run[0..]
    else
        return .{ .err = try arena.dupe(u8, "missing `runs`") };

    var out: std.ArrayList(Suite) = .empty;
    for (runs, 0..) |run_val, i| {
        const run_what = try std.fmt.allocPrint(arena, "runs[{d}]", .{i});
        const run_obj = switch (run_val) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s} must be a JSON object", .{run_what}) },
        };
        const tc_val = run_obj.get("testcases") orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s} is missing `testcases`", .{run_what}) };
        };
        const testcases = switch (tc_val) {
            .array => |arr| arr.items,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s}.testcases must be an array", .{run_what}) },
        };

        var names: std.ArrayList([]const u8) = .empty;
        var cases: std.ArrayList(Case) = .empty;
        var time_ms: u64 = 0;

        var system = (switch (try optStr(arena, run_obj, "system", run_what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) orelse "reframe";
        if (system.len == 0) system = "reframe";
        const partition = (switch (try optStr(arena, run_obj, "partition", run_what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) orelse "default";
        const environ = (switch (try optStr(arena, run_obj, "environ", run_what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) orelse "default";

        for (testcases, 0..) |item, j| {
            const case_what = try std.fmt.allocPrint(arena, "runs[{d}].testcases[{d}]", .{ i, j });
            const case_obj = switch (item) {
                .object => |o| o,
                else => return .{ .err = try std.fmt.allocPrint(arena, "{s} must be a JSON object", .{case_what}) },
            };
            const name = switch (try reqStr(arena, case_obj, "name", case_what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            const result = switch (try reqStr(arena, case_obj, "result", case_what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            const status = try std.ascii.allocLowerString(arena, result);
            const case_ms = switch (try firstSeconds(
                arena,
                case_obj,
                &.{ "time_total", "duration_seconds", "duration", "time_elapsed" },
                case_what,
            )) {
                .ok => |ms| ms,
                .err => |e| return .{ .err = e },
            };
            if (case_ms) |ms| {
                time_ms = std.math.add(u64, time_ms, ms) catch {
                    return .{ .err = try std.fmt.allocPrint(arena, "{s} duration is too large", .{case_what}) };
                };
            }

            var fields: std.ArrayList(Prop) = .empty;
            try fields.append(arena, .{ .name = "result", .value = result });
            try fields.append(arena, .{ .name = "name", .value = name });
            if (switch (try optStr(arena, case_obj, "fail_reason", case_what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            }) |reason| {
                try fields.append(arena, .{ .name = "fail_reason", .value = reason });
            }
            if (switch (try optStr(arena, case_obj, "stdout", case_what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            }) |stdout_s| {
                try fields.append(arena, .{ .name = "stdout", .value = stdout_s });
            }
            if (switch (try optStr(arena, case_obj, "stderr", case_what)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            }) |stderr_s| {
                try fields.append(arena, .{ .name = "stderr", .value = stderr_s });
            }

            const is_ok = std.mem.eql(u8, status, "success") or
                std.mem.eql(u8, status, "passed") or
                std.mem.eql(u8, status, "pass") or
                std.mem.eql(u8, status, "ok");
            const body: ?Body = if (is_ok)
                null
            else if (std.mem.eql(u8, status, "skipped"))
                .{ .skipped = true, .type_attr = "", .message = result, .lines = fields.items }
            else
                .{ .skipped = false, .type_attr = result, .message = result, .lines = fields.items };

            try names.append(arena, name);
            try cases.append(arena, .{
                .name = "",
                .file = null,
                .time_ms = case_ms,
                .body = body,
            });
        }

        const display = try disambiguate(arena, names.items);
        for (cases.items, display) |*case, shown| {
            case.name = shown;
        }

        var props: std.ArrayList(Prop) = .empty;
        try props.append(arena, .{ .name = "source", .value = "reframe-report" });
        try props.append(arena, .{ .name = "report", .value = label });
        try props.append(arena, .{ .name = "run_index", .value = try std.fmt.allocPrint(arena, "{d}", .{i + 1}) });
        try props.append(arena, .{ .name = "system", .value = system });
        try props.append(arena, .{ .name = "partition", .value = partition });
        try props.append(arena, .{ .name = "environ", .value = environ });
        if (switch (try optStr(arena, obj, "report_version", "reframe report")) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) |version| {
            try props.append(arena, .{ .name = "report_version", .value = version });
        }

        const suite_name = try std.fmt.allocPrint(arena, "reframe/{s}/{s}/{s}", .{ system, partition, environ });
        const time_start = switch (try optStr(arena, run_obj, "time_start", run_what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        const timestamp = time_start orelse switch (try optStr(arena, run_obj, "started_at", run_what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };

        try out.append(arena, .{
            .name = suite_name,
            .class = suite_name,
            .hostname = partition,
            .timestamp = timestamp,
            .time_ms = time_ms,
            .props = props,
            .cases = cases.items,
        });
    }

    return .{ .ok = out.items };
}

fn parseSuite(arena: Allocator, value: std.json.Value) !union(enum) { ok: Suite, err: []u8 } {
    const obj = switch (value) {
        .object => |o| o,
        else => return .{ .err = try arena.dupe(u8, "result must be a JSON object") },
    };
    const kind = switch (try reqStr(arena, obj, "kind", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try std.fmt.allocPrint(arena, "expected kind `result`, found `{s}`", .{kind}) };
    }
    if (obj.get("schema_version")) |sv| {
        if (eb.jsonAsU64(sv) != 1) {
            return .{ .err = try arena.dupe(u8, "schema_version must be 1") };
        }
    } else {
        return .{ .err = try arena.dupe(u8, "missing `schema_version`") };
    }

    const site = switch (try reqStr(arena, obj, "site", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const target = switch (try reqStr(arena, obj, "target", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const build_type = switch (try reqStr(arena, obj, "build_type", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const run_id = switch (try reqStr(arena, obj, "run_id", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const exit_code = switch (try reqI64(arena, obj, "exit_code", "result")) {
        .ok => |n| n,
        .err => |e| return .{ .err = e },
    };

    const lines_val = obj.get("lines") orelse return .{ .err = try arena.dupe(u8, "missing `lines`") };
    const lines = switch (lines_val) {
        .array => |arr| arr.items,
        else => return .{ .err = try arena.dupe(u8, "`lines` must be an array") },
    };

    var cases: std.ArrayList(Case) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var line_ms: u64 = 0;
    var failures: usize = 0;

    for (lines, 0..) |item, i| {
        const what = try std.fmt.allocPrint(arena, "lines[{d}]", .{i});
        const line = switch (item) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s} must be a JSON object", .{what}) },
        };
        const easyconfig = switch (try reqStr(arena, line, "easyconfig", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        const status = switch (try reqStr(arena, line, "status", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        if (status.len == 0) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}.status must not be empty", .{what}) };
        }
        const phase = switch (try reqStr(arena, line, "phase", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        const unit = switch (try reqStr(arena, line, "unit", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
        const time_ms = switch (try optSeconds(arena, line, "duration_seconds", what)) {
            .ok => |ms| ms,
            .err => |e| return .{ .err = e },
        };
        if (time_ms) |ms| {
            line_ms = std.math.add(u64, line_ms, ms) catch {
                return .{ .err = try std.fmt.allocPrint(arena, "{s}.duration_seconds is too large", .{what}) };
            };
        }

        var fields: std.ArrayList(Prop) = .empty;
        try fields.append(arena, .{ .name = "easyconfig", .value = easyconfig });
        try fields.append(arena, .{ .name = "status", .value = status });
        try fields.append(arena, .{ .name = "phase", .value = phase });
        try fields.append(arena, .{ .name = "unit", .value = unit });
        if (switch (try optI64(arena, line, "exit_code", what)) {
            .ok => |n| n,
            .err => |e| return .{ .err = e },
        }) |code| {
            try fields.append(arena, .{ .name = "exit_code", .value = try std.fmt.allocPrint(arena, "{d}", .{code}) });
        }
        if (switch (try optI64(arena, line, "translated_from", what)) {
            .ok => |n| n,
            .err => |e| return .{ .err = e },
        }) |code| {
            try fields.append(arena, .{ .name = "translated_from", .value = try std.fmt.allocPrint(arena, "{d}", .{code}) });
        }
        if (switch (try optStr(arena, line, "note", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) |note| {
            try fields.append(arena, .{ .name = "note", .value = note });
        }
        if (switch (try optStr(arena, line, "log", what)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) |log| {
            try fields.append(arena, .{ .name = "log", .value = log });
        }

        const body: ?Body = if (std.mem.eql(u8, status, "success"))
            null
        else if (std.mem.eql(u8, status, "skipped"))
            .{ .skipped = true, .type_attr = "", .message = status, .lines = fields.items }
        else blk: {
            failures += 1;
            break :blk .{ .skipped = false, .type_attr = status, .message = status, .lines = fields.items };
        };

        try names.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ target, easyconfig }));
        try cases.append(arena, .{
            .name = "",
            .file = easyconfig,
            .time_ms = time_ms,
            .body = body,
        });
    }

    if (exit_code != 0 and failures == 0) {
        var fields: std.ArrayList(Prop) = .empty;
        const exit_str = try std.fmt.allocPrint(arena, "{d}", .{exit_code});
        try fields.append(arena, .{ .name = "exit_code", .value = exit_str });
        if (switch (try optStr(arena, obj, "interrupted_by", "result")) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) |why| {
            try fields.append(arena, .{ .name = "interrupted_by", .value = why });
        }
        if (switch (try optStr(arena, obj, "message", "result")) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        }) |msg| {
            try fields.append(arena, .{ .name = "message", .value = msg });
        }
        try names.append(arena, try std.fmt.allocPrint(arena, "{s}/run", .{target}));
        try cases.append(arena, .{
            .name = "",
            .file = null,
            .time_ms = null,
            .body = .{
                .skipped = false,
                .type_attr = "exit",
                .message = exit_str,
                .lines = fields.items,
            },
        });
    }

    const display = try disambiguate(arena, names.items);
    for (cases.items, display) |*case, shown| {
        case.name = shown;
    }

    const suite_time_ms = (switch (try optSeconds(arena, obj, "duration_seconds", "result")) {
        .ok => |ms| ms,
        .err => |e| return .{ .err = e },
    }) orelse line_ms;

    var props: std.ArrayList(Prop) = .empty;
    try props.append(arena, .{ .name = "schema_version", .value = "1" });
    try props.append(arena, .{ .name = "site", .value = site });
    try props.append(arena, .{ .name = "target", .value = target });
    try props.append(arena, .{ .name = "build_type", .value = build_type });
    try props.append(arena, .{ .name = "run_id", .value = run_id });
    if (switch (try optStr(arena, obj, "list", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    }) |list| {
        try props.append(arena, .{ .name = "list", .value = list });
    }
    if (switch (try optStr(arena, obj, "log_dir", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    }) |log_dir| {
        try props.append(arena, .{ .name = "log_dir", .value = log_dir });
    }
    if (switch (try optBool(arena, obj, "sharded", "result")) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    }) |sharded| {
        try props.append(arena, .{ .name = "sharded", .value = if (sharded) "true" else "false" });
    }
    try props.append(arena, .{ .name = "exit_code", .value = try std.fmt.allocPrint(arena, "{d}", .{exit_code}) });
    if (switch (try optStr(arena, obj, "interrupted_by", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    }) |why| {
        try props.append(arena, .{ .name = "interrupted_by", .value = why });
    }
    if (switch (try optStr(arena, obj, "message", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    }) |msg| {
        try props.append(arena, .{ .name = "message", .value = msg });
    }

    const suite_name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ site, target });
    const started_at = switch (try optStr(arena, obj, "started_at", "result")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };

    return .{ .ok = .{
        .name = suite_name,
        .class = suite_name,
        .hostname = target,
        .timestamp = started_at,
        .time_ms = suite_time_ms,
        .props = props,
        .cases = cases.items,
    } };
}

fn failureCount(suites: []const Suite) usize {
    var total: usize = 0;
    for (suites) |s| {
        for (s.cases) |c| {
            if (c.body) |b| {
                if (!b.skipped) total += 1;
            }
        }
    }
    return total;
}

fn formatDocument(arena: Allocator, suites: []const Suite) ![]u8 {
    var tests_count: usize = 0;
    var skipped_count: usize = 0;
    var total_ms: u64 = 0;
    for (suites) |s| {
        tests_count += s.cases.len;
        total_ms = total_ms +| s.time_ms;
        for (s.cases) |c| {
            if (c.body) |b| {
                if (b.skipped) skipped_count += 1;
            }
        }
    }
    const failures = failureCount(suites);

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try w.print(
        "<testsuites name=\"eb-pipeline\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\" time=\"{d}.{d:0>3}\">\n",
        .{ tests_count, failures, skipped_count, total_ms / 1000, total_ms % 1000 },
    );
    for (suites) |s| {
        try writeSuite(arena, w, &s);
    }
    try w.writeAll("</testsuites>\n");
    return aw.toOwnedSlice();
}

fn writeSuite(arena: Allocator, w: *std.Io.Writer, suite: *const Suite) !void {
    var failures: usize = 0;
    var skipped: usize = 0;
    for (suite.cases) |c| {
        if (c.body) |b| {
            if (b.skipped) skipped += 1 else failures += 1;
        }
    }
    const name_esc = try escapeAttr(arena, suite.name);
    const host_esc = try escapeAttr(arena, suite.hostname);
    try w.print(
        "  <testsuite name=\"{s}\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\" time=\"{d}.{d:0>3}\"",
        .{ name_esc, suite.cases.len, failures, skipped, suite.time_ms / 1000, suite.time_ms % 1000 },
    );
    if (suite.timestamp) |ts| {
        try w.print(" timestamp=\"{s}\"", .{try escapeAttr(arena, ts)});
    }
    try w.print(" hostname=\"{s}\">\n", .{host_esc});
    try w.writeAll("    <properties>\n");
    for (suite.props.items) |prop| {
        try w.print(
            "      <property name=\"{s}\" value=\"{s}\"/>\n",
            .{ try escapeAttr(arena, prop.name), try escapeAttr(arena, prop.value) },
        );
    }
    try w.writeAll("    </properties>\n");
    for (suite.cases) |*case| {
        try writeCase(arena, w, suite.class, case);
    }
    try w.writeAll("  </testsuite>\n");
}

fn writeCase(arena: Allocator, w: *std.Io.Writer, class: []const u8, case: *const Case) !void {
    try w.print(
        "    <testcase name=\"{s}\" classname=\"{s}\"",
        .{ try escapeAttr(arena, case.name), try escapeAttr(arena, class) },
    );
    if (case.file) |file| {
        try w.print(" file=\"{s}\"", .{try escapeAttr(arena, file)});
    }
    if (case.time_ms) |ms| {
        try w.print(" time=\"{d}.{d:0>3}\"", .{ ms / 1000, ms % 1000 });
    }
    if (case.body) |body| {
        try w.writeAll(">\n");
        const tag: []const u8 = if (body.skipped) "skipped" else "failure";
        try w.print("      <{s}", .{tag});
        if (!body.skipped) {
            try w.print(" type=\"{s}\"", .{try escapeAttr(arena, body.type_attr)});
        }
        try w.print(" message=\"{s}\">\n", .{try escapeAttr(arena, body.message)});
        for (body.lines) |entry| {
            try w.print("        {s}: {s}\n", .{ entry.name, try escapeText(arena, entry.value) });
        }
        try w.print("      </{s}>\n    </testcase>\n", .{tag});
    } else {
        try w.writeAll("/>\n");
    }
}

fn disambiguate(arena: Allocator, names: []const []const u8) ![]const []const u8 {
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var out = try arena.alloc([]const u8, names.len);
    for (names, 0..) |name, idx| {
        var n: usize = 1;
        var candidate = name;
        while (true) {
            const escaped = try escapeAttr(arena, candidate);
            const gop = try used.getOrPut(arena, escaped);
            if (!gop.found_existing) break;
            n += 1;
            candidate = try std.fmt.allocPrint(arena, "{s} #{d}", .{ name, n });
        }
        out[idx] = candidate;
    }
    return out;
}

fn xmlChar(cp: u21) bool {
    return cp == 0x9 or cp == 0xA or cp == 0xD or
        (cp >= 0x20 and cp <= 0xD7FF) or
        (cp >= 0xE000 and cp <= 0xFFFD) or
        (cp >= 0x10000 and cp <= 0x10FFFF);
}

fn pushEscaped(out: *std.ArrayList(u8), arena: Allocator, cp: u21) Allocator.Error!void {
    switch (cp) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        '\'' => try out.appendSlice(arena, "&apos;"),
        else => {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch return;
            try out.appendSlice(arena, buf[0..n]);
        },
    }
}

fn escapeAttr(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\n' or cp == '\r' or cp == '\t') {
            try out.append(arena, ' ');
        } else if (xmlChar(cp)) {
            try pushEscaped(&out, arena, cp);
        }
    }
    return out.toOwnedSlice(arena);
}

fn escapeText(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (xmlChar(cp)) {
            try pushEscaped(&out, arena, cp);
        }
    }
    return out.toOwnedSlice(arena);
}

fn reqStr(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: []const u8, err: []u8 } {
    const val = obj.get(key) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s} is missing `{s}`", .{ what, key }) };
    };
    return switch (val) {
        .string => |s| .{ .ok = s },
        else => .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be a string", .{ what, key }) },
    };
}

fn optStr(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: ?[]const u8, err: []u8 } {
    const val = obj.get(key) orelse return .{ .ok = null };
    return switch (val) {
        .null => .{ .ok = null },
        .string => |s| .{ .ok = s },
        else => .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be a string", .{ what, key }) },
    };
}

fn reqI64(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: i64, err: []u8 } {
    const val = obj.get(key) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s} is missing `{s}`", .{ what, key }) };
    };
    const n = eb.jsonAsI64(val) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be an integer", .{ what, key }) };
    };
    return .{ .ok = n };
}

fn optI64(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: ?i64, err: []u8 } {
    const val = obj.get(key) orelse return .{ .ok = null };
    if (val == .null) return .{ .ok = null };
    const n = eb.jsonAsI64(val) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be an integer", .{ what, key }) };
    };
    return .{ .ok = n };
}

fn optBool(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: ?bool, err: []u8 } {
    const val = obj.get(key) orelse return .{ .ok = null };
    return switch (val) {
        .null => .{ .ok = null },
        .bool => |b| .{ .ok = b },
        else => .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be a boolean", .{ what, key }) },
    };
}

fn optSeconds(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: ?u64, err: []u8 } {
    const val = obj.get(key) orelse return .{ .ok = null };
    if (val == .null) return .{ .ok = null };
    const is_num = switch (val) {
        .integer, .float, .number_string => true,
        else => false,
    };
    if (!is_num) {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be a number of seconds", .{ what, key }) };
    }
    const f = eb.jsonAsF64(val) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be a finite number of seconds", .{ what, key }) };
    };
    const field_what = try std.fmt.allocPrint(arena, "{s}.{s}", .{ what, key });
    const max_seconds: f64 = (@as(f64, @floatFromInt(std.math.maxInt(u64))) + 0.5) / 1000.0;
    const checked = switch (eb.checkedDurationSeconds(f, max_seconds)) {
        .ok => |v| v,
        .err => |err| switch (err) {
            .invalid => return .{ .err = try std.fmt.allocPrint(arena, "{s} must be a finite number of seconds >= 0", .{field_what}) },
            .too_large => return .{ .err = try std.fmt.allocPrint(arena, "{s} is too large", .{field_what}) },
        },
    };
    return .{ .ok = @as(u64, @intFromFloat(@round(checked * 1000.0))) };
}

fn firstSeconds(
    arena: Allocator,
    obj: std.json.ObjectMap,
    keys: []const []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: ?u64, err: []u8 } {
    for (keys) |key| {
        const res = try optSeconds(arena, obj, key, what);
        switch (res) {
            .ok => |maybe| if (maybe) |ms| return .{ .ok = ms },
            .err => |e| return .{ .err = e },
        }
    }
    return .{ .ok = null };
}

test "disambiguate keeps xml-escaped testcase names distinct" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const names = [_][]const u8{ "cpu/A.eb", "cpu/A.eb", "cpu/A\x01.eb #2" };
    const shown = try disambiguate(arena, &names);
    try std.testing.expectEqualStrings("cpu/A.eb", shown[0]);
    try std.testing.expectEqualStrings("cpu/A.eb #2", shown[1]);
    try std.testing.expectEqualStrings("cpu/A\x01.eb #2 #2", shown[2]);
}

//! Write a site-admin triage report from one `eb-pipeline run --result` file
//! (parity port of `src/bin/eb-admin-report.rs`).
const std = @import("std");
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const classify = @import("classify");
const env_mod = zc.env;
const proc = zc.proc;

const Allocator = std.mem.Allocator;
const help_text: []const u8 = @embedFile("eb_admin_report_help");

const Args = struct {
    result: []const u8,
    out: ?[]const u8,
    max_lines: usize,
    log_tail_lines: usize,
};

const Line = struct {
    easyconfig: []const u8,
    phase: []const u8,
    unit: []const u8,
    status: []const u8,
    exit_code: ?i64,
    note: ?[]const u8,
    log: ?[]const u8,
};

const CountEntry = struct {
    key: []const u8,
    count: usize,
};

const Parsed = struct {
    site: []const u8,
    target: []const u8,
    build_type: []const u8,
    run_id: []const u8,
    exit_code: i64,
    started_at: ?[]const u8,
    ended_at: ?[]const u8,
    counts: []CountEntry,
    lines: []Line,
};

const Systemic = union(enum) {
    no,
    yes: struct { kind: []const u8, count: usize },
    unknown,
};

const ExitCount = struct {
    code: i64,
    count: usize,
};

const Analysis = struct {
    unfinished: []usize,
    failed: []usize,
    dominant_failed_exit: ?ExitCount,
    signature_counts: []CountEntry,
    systemic: Systemic,
    classify_errors: [][]u8,

    fn deinit(self: *Analysis, gpa: Allocator) void {
        gpa.free(self.unfinished);
        gpa.free(self.failed);
        for (self.signature_counts) |e| gpa.free(e.key);
        gpa.free(self.signature_counts);
        for (self.classify_errors) |e| gpa.free(e);
        gpa.free(self.classify_errors);
    }
};

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const argv = init.args.toSlice(gpa) catch {
        eb.logLine("eb-admin-report: out of memory");
        return eb.usage_exit;
    };
    defer gpa.free(argv);

    const env_map = env_mod.Env.fromEnvp(init.environ.block.slice.ptr);
    const envp: proc.Envp = init.environ.block.slice.ptr;

    const code = runMain(gpa, argv[1..], env_map, envp) catch |err| {
        eb.logPrint("eb-admin-report: internal error: {s}", .{@errorName(err)});
        return eb.usage_exit;
    };
    return code;
}

fn failMsg(msg: []const u8) u8 {
    var buf: [1024]u8 = undefined;
    const n = @min(msg.len, buf.len);
    for (msg[0..n], 0..) |c, i| buf[i] = if (c < 0x20 or c == 0x7f) ' ' else c;
    eb.logPrint("eb-admin-report: {s}", .{buf[0..n]});
    return eb.usage_exit;
}

fn writePlain(w: *std.Io.Writer, s: []const u8, table: bool) std.Io.Writer.Error!void {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f or c == '`' or (table and c == '|')) {
            try w.writeByte(' ');
        } else {
            try w.writeByte(c);
        }
    }
}

const ParseOutcome = union(enum) {
    ok: Args,
    early_exit: u8,
    err: []u8,
};

fn parseArgs(gpa: Allocator, words: []const []const u8, env_map: env_mod.Env) !ParseOutcome {
    var result: ?[]const u8 = eb.envValue(env_map, "EB_PIPELINE_RESULT");
    var out: ?[]const u8 = null;
    var max_lines: usize = 20;
    var log_tail_lines: usize = 1;

    var idx: usize = 0;
    while (idx < words.len) {
        const raw = words[idx];
        idx += 1;

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (isValueFlag(fv.flag)) {
                if (fv.value.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{fv.flag}) };
                }
                if (try assignFlag(gpa, fv.flag, fv.value, &result, &out, &max_lines, &log_tail_lines)) |err_msg| {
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
            if (try eb.writeStdoutPrefixed(gpa, help_text, "cannot write help")) |err_msg| {
                return .{ .err = err_msg };
            }
            return .{ .early_exit = 0 };
        }
        if (std.mem.eql(u8, word, "-V") or std.mem.eql(u8, word, "--version")) {
            const ver = "eb-admin-report " ++ build_options.version ++ "\n";
            if (try eb.writeStdoutPrefixed(gpa, ver, "cannot write version")) |err_msg| {
                return .{ .err = err_msg };
            }
            return .{ .early_exit = 0 };
        }
        if (isValueFlag(word)) {
            const val = eb.separateOsValue(words, &idx) orelse {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{word}) };
            };
            if (try assignFlag(gpa, word, val, &result, &out, &max_lines, &log_tail_lines)) |err_msg| {
                return .{ .err = err_msg };
            }
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
    }

    const res_path = result orelse return .{ .err = try gpa.dupe(u8, "--result is required") };
    return .{ .ok = .{
        .result = res_path,
        .out = out,
        .max_lines = max_lines,
        .log_tail_lines = log_tail_lines,
    } };
}

fn isValueFlag(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "--result") or
        std.mem.eql(u8, flag, "--out") or
        std.mem.eql(u8, flag, "--max-lines") or
        std.mem.eql(u8, flag, "--log-tail-lines");
}

fn assignFlag(
    gpa: Allocator,
    flag: []const u8,
    value: []const u8,
    result: *?[]const u8,
    out: *?[]const u8,
    max_lines: *usize,
    log_tail_lines: *usize,
) !?[]u8 {
    if (std.mem.eql(u8, flag, "--result")) {
        result.* = value;
        return null;
    }
    if (std.mem.eql(u8, flag, "--out")) {
        if (out.* != null) return try gpa.dupe(u8, "--out given twice");
        out.* = value;
        return null;
    }
    if (std.mem.eql(u8, flag, "--max-lines")) {
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        const parsed = parsePositiveUsize(gpa, s, "--max-lines") catch |err| return err;
        switch (parsed) {
            .ok => |v| {
                max_lines.* = v;
                return null;
            },
            .err => |msg| return msg,
        }
    }
    if (std.mem.eql(u8, flag, "--log-tail-lines")) {
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        const parsed = parsePositiveUsize(gpa, s, "--log-tail-lines") catch |err| return err;
        switch (parsed) {
            .ok => |v| {
                log_tail_lines.* = v;
                return null;
            },
            .err => |msg| return msg,
        }
    }
    unreachable;
}

fn parsePositiveUsize(gpa: Allocator, raw: []const u8, flag: []const u8) Allocator.Error!union(enum) { ok: usize, err: []u8 } {
    if (raw.len == 0 or raw[0] == '+' or raw[0] == '-') {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} expects a positive integer", .{flag}) };
    }
    const v = std.fmt.parseInt(usize, raw, 10) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} expects a positive integer", .{flag}) };
    };
    if (v == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be >= 1", .{flag}) };
    }
    return .{ .ok = v };
}

fn runMain(gpa: Allocator, words: []const []const u8, env_map: env_mod.Env, envp: proc.Envp) !u8 {
    const args = switch (try parseArgs(gpa, words, env_map)) {
        .ok => |a| a,
        .early_exit => |code| return code,
        .err => |msg| {
            defer gpa.free(msg);
            return failMsg(msg);
        },
    };

    if (try eb.refuseOutputAlias(gpa, "--out", args.out, &.{
        .{ .option = "--result", .path = args.result },
    })) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }

    var loaded = switch (try eb.readJsonOutput(gpa, args.result, "eb-pipeline run")) {
        .ok => |v| v,
        .err => |msg| {
            defer gpa.free(msg);
            return failMsg(msg);
        },
    };
    defer {
        loaded.parsed.deinit();
        gpa.free(loaded.bytes);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = switch (try parseResult(arena, loaded.parsed.value)) {
        .ok => |p| p,
        .err => |msg| return failMsg(msg),
    };

    var analysis = try analyze(gpa, &parsed, env_map, envp);
    defer analysis.deinit(gpa);

    const report = try renderReport(gpa, args.result, &parsed, &analysis, args.max_lines, args.log_tail_lines);
    defer gpa.free(report);

    if (args.out) |out_path| {
        if (!std.mem.eql(u8, out_path, "-")) {
            if (try eb.writeAtomic(gpa, out_path, report)) |err_msg| {
                defer gpa.free(err_msg);
                const shown = try eb.displayLossy(gpa, out_path);
                defer gpa.free(shown);
                const full = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ shown, err_msg });
                defer gpa.free(full);
                return failMsg(full);
            }
            return 0;
        }
    }

    if (try eb.writeStdoutPrefixed(gpa, report, "cannot write the report")) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }
    return 0;
}

const ParseResultOutcome = union(enum) {
    ok: Parsed,
    err: []u8,
};

fn countEntryLess(_: void, a: CountEntry, b: CountEntry) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn parseResult(arena: Allocator, value: std.json.Value) !ParseResultOutcome {
    const obj = switch (value) {
        .object => |o| o,
        else => return .{ .err = try arena.dupe(u8, "result must be a JSON object") },
    };
    const kind = switch (try reqStr(arena, obj, "kind", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try arena.dupe(u8, "expected kind `result`") };
    }

    var counts_list: std.ArrayList(CountEntry) = .empty;
    if (obj.get("counts")) |raw_counts| {
        const counts_obj = switch (raw_counts) {
            .object => |o| o,
            else => return .{ .err = try arena.dupe(u8, "result.counts must be a JSON object") },
        };
        var it = counts_obj.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            const n = eb.jsonAsU64(v) orelse {
                return .{ .err = try std.fmt.allocPrint(arena, "result.counts.{s} must be an unsigned integer", .{k}) };
            };
            try counts_list.append(arena, .{ .key = k, .count = @intCast(n) });
        }
        std.mem.sort(CountEntry, counts_list.items, {}, countEntryLess);
    }

    const raw_lines = switch (try reqArray(arena, obj, "lines", "result")) {
        .ok => |arr| arr,
        .err => |msg| return .{ .err = msg },
    };
    var lines_list: std.ArrayList(Line) = .empty;
    try lines_list.ensureTotalCapacity(arena, raw_lines.len);
    for (raw_lines, 0..) |line_val, index| {
        const what = try std.fmt.allocPrint(arena, "result.lines[{d}]", .{index});
        const line_obj = switch (line_val) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s} must be a JSON object", .{what}) },
        };
        const easyconfig = switch (try reqStr(arena, line_obj, "easyconfig", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        const phase = switch (try reqStr(arena, line_obj, "phase", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        const unit = switch (try reqStr(arena, line_obj, "unit", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        const status = switch (try reqStr(arena, line_obj, "status", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        const exit_code = switch (try optI64(arena, line_obj, "exit_code", what)) {
            .ok => |n| n,
            .err => |msg| return .{ .err = msg },
        };
        const note = switch (try optStr(arena, line_obj, "note", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        const log = switch (try optStr(arena, line_obj, "log", what)) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        try lines_list.append(arena, .{
            .easyconfig = easyconfig,
            .phase = phase,
            .unit = unit,
            .status = status,
            .exit_code = exit_code,
            .note = note,
            .log = log,
        });
    }

    const site = switch (try reqStr(arena, obj, "site", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    const target = switch (try reqStr(arena, obj, "target", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    const build_type = switch (try reqStr(arena, obj, "build_type", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    const run_id = switch (try reqStr(arena, obj, "run_id", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    const exit_code = switch (try reqI64(arena, obj, "exit_code", "result")) {
        .ok => |n| n,
        .err => |msg| return .{ .err = msg },
    };
    const started_at = switch (try optStr(arena, obj, "started_at", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };
    const ended_at = switch (try optStr(arena, obj, "ended_at", "result")) {
        .ok => |s| s,
        .err => |msg| return .{ .err = msg },
    };

    return .{ .ok = .{
        .site = site,
        .target = target,
        .build_type = build_type,
        .run_id = run_id,
        .exit_code = exit_code,
        .started_at = started_at,
        .ended_at = ended_at,
        .counts = counts_list.items,
        .lines = lines_list.items,
    } };
}

fn analyze(
    gpa: Allocator,
    parsed: *const Parsed,
    env_map: env_mod.Env,
    envp: proc.Envp,
) !Analysis {
    var unfinished: std.ArrayList(usize) = .empty;
    errdefer unfinished.deinit(gpa);
    var failed: std.ArrayList(usize) = .empty;
    errdefer failed.deinit(gpa);

    for (parsed.lines, 0..) |line, index| {
        if (!std.mem.eql(u8, line.status, "success")) {
            try unfinished.append(gpa, index);
            if (std.mem.eql(u8, line.status, "failed")) {
                try failed.append(gpa, index);
            }
        }
    }

    const dominant_failed_exit = try dominantExitCode(gpa, parsed.lines, failed.items);

    var sig_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer {
        var it = sig_map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        sig_map.deinit(gpa);
    }

    var infra_kind: ?[]const u8 = null;
    var infra_distinct: usize = 0;

    var classify_errors: std.ArrayList([]u8) = .empty;
    errdefer {
        for (classify_errors.items) |e| gpa.free(e);
        classify_errors.deinit(gpa);
    }

    var every_infrastructure = true;
    var undecided = false;

    for (failed.items) |idx| {
        const line = parsed.lines[idx];
        const raw_log = line.log orelse {
            every_infrastructure = false;
            continue;
        };
        const text = eb.readTextFile(gpa, raw_log, 64 << 20) catch |err| {
            const detail: []u8 = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
                error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
                else => |sys_err| try eb.formatOsError(gpa, sys_err),
            };
            defer gpa.free(detail);
            const shown = try eb.displayLossy(gpa, raw_log);
            defer gpa.free(shown);
            try classify_errors.append(gpa, try std.fmt.allocPrint(gpa, "{s}: cannot read `{s}`: {s}", .{ line.easyconfig, shown, detail }));
            undecided = true;
            continue;
        };
        defer gpa.free(text);

        var job = switch (try classify.classifyLog(gpa, env_map, envp, raw_log)) {
            .ok => |j| j,
            .err => |err_msg| {
                defer gpa.free(err_msg);
                try classify_errors.append(gpa, try std.fmt.allocPrint(gpa, "{s}: {s}", .{ line.easyconfig, err_msg }));
                undecided = true;
                continue;
            },
        };
        defer job.deinit(gpa);

        const sig = try formatSignature(gpa, job.class, job.sub_class);
        if (sig_map.getPtr(sig)) |cnt| {
            cnt.* += 1;
            gpa.free(sig);
        } else {
            try sig_map.put(gpa, sig, 1);
        }

        if (classify.infrastructureClass(&job, text)) |kind| {
            if (infra_kind) |prev| {
                if (!std.mem.eql(u8, prev, kind)) {
                    infra_distinct += 1;
                }
            } else {
                infra_kind = kind;
                infra_distinct = 1;
            }
        } else {
            every_infrastructure = false;
        }
    }

    var sig_counts: std.ArrayList(CountEntry) = .empty;
    errdefer {
        for (sig_counts.items) |e| gpa.free(e.key);
        sig_counts.deinit(gpa);
    }
    var sig_it = sig_map.iterator();
    while (sig_it.next()) |entry| {
        try sig_counts.append(gpa, .{
            .key = try gpa.dupe(u8, entry.key_ptr.*),
            .count = entry.value_ptr.*,
        });
    }
    std.mem.sort(CountEntry, sig_counts.items, {}, countEntryLess);

    const systemic: Systemic = if (failed.items.len < 2 or
        failed.items.len != parsed.lines.len or
        !every_infrastructure or
        infra_distinct > 1)
        .no
    else if (undecided)
        .unknown
    else
        .{ .yes = .{ .kind = infra_kind.?, .count = failed.items.len } };

    return .{
        .unfinished = try unfinished.toOwnedSlice(gpa),
        .failed = try failed.toOwnedSlice(gpa),
        .dominant_failed_exit = dominant_failed_exit,
        .signature_counts = try sig_counts.toOwnedSlice(gpa),
        .systemic = systemic,
        .classify_errors = try classify_errors.toOwnedSlice(gpa),
    };
}

fn formatSignature(gpa: Allocator, class: []const u8, sub_class: []const u8) Allocator.Error![]u8 {
    if (class.len > 0 and sub_class.len > 0) {
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ class, sub_class });
    }
    if (class.len > 0) return gpa.dupe(u8, class);
    if (sub_class.len > 0) return gpa.dupe(u8, sub_class);
    return gpa.dupe(u8, "unclassified");
}

fn exitCountLess(_: void, a: ExitCount, b: ExitCount) bool {
    return a.code < b.code;
}

fn dominantExitCode(
    gpa: Allocator,
    lines: []const Line,
    failed_indices: []const usize,
) Allocator.Error!?ExitCount {
    var counts: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    defer counts.deinit(gpa);
    for (failed_indices) |idx| {
        if (lines[idx].exit_code) |code| {
            const gop = try counts.getOrPut(gpa, code);
            if (gop.found_existing) {
                gop.value_ptr.* += 1;
            } else {
                gop.value_ptr.* = 1;
            }
        }
    }
    if (counts.count() == 0) return null;

    var items: std.ArrayList(ExitCount) = .empty;
    defer items.deinit(gpa);
    var it = counts.iterator();
    while (it.next()) |e| {
        try items.append(gpa, .{ .code = e.key_ptr.*, .count = e.value_ptr.* });
    }
    std.mem.sort(ExitCount, items.items, {}, exitCountLess);

    var best = items.items[0];
    for (items.items[1..]) |item| {
        if (item.count >= best.count) best = item;
    }
    return .{ .code = best.code, .count = best.count };
}

fn renderReport(
    gpa: Allocator,
    result_path: []const u8,
    parsed: *const Parsed,
    analysis: *const Analysis,
    max_lines: usize,
    log_tail_lines: usize,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;

    const shown_result = try eb.displayLossy(gpa, result_path);
    defer gpa.free(shown_result);

    try w.writeAll("# eb-admin-report\n\n");
    try w.writeAll("- Result: `");
    try writePlain(w, shown_result, false);
    try w.writeAll("`\n- Site: `");
    try writePlain(w, parsed.site, false);
    try w.writeAll("`\n- Target: `");
    try writePlain(w, parsed.target, false);
    try w.writeAll("`\n- Build type: `");
    try writePlain(w, parsed.build_type, false);
    try w.writeAll("`\n- Run id: `");
    try writePlain(w, parsed.run_id, false);
    try w.print("`\n- Exit code: `{d}`\n", .{parsed.exit_code});
    if (parsed.started_at) |started| {
        try w.writeAll("- Started: `");
        try writePlain(w, started, false);
        try w.writeAll("`\n");
    }
    if (parsed.ended_at) |ended| {
        try w.writeAll("- Ended: `");
        try writePlain(w, ended, false);
        try w.writeAll("`\n");
    }
    try w.writeByte('\n');

    try w.writeAll("## Counts\n\n");
    try w.writeAll("| status | count |\n|---|---:|\n");
    if (parsed.counts.len == 0) {
        try w.writeAll("| (none) | 0 |\n");
    } else {
        for (parsed.counts) |entry| {
            try w.writeAll("| ");
            try writePlain(w, entry.key, true);
            try w.print(" | {d} |\n", .{entry.count});
        }
    }
    try w.writeByte('\n');

    try w.writeAll("## Triage\n\n");
    try w.print("- Unfinished lines: {d} of {d}\n", .{ analysis.unfinished.len, parsed.lines.len });
    try w.print("- Failed lines: {d}\n", .{analysis.failed.len});
    if (analysis.dominant_failed_exit) |dom| {
        try w.print("- Dominant failed exit code: `{d}` on `{d}` line(s)\n", .{ dom.code, dom.count });
    }
    try w.print("- Failure signatures observed: {d}\n", .{analysis.signature_counts.len});
    const sys_label: []const u8 = switch (analysis.systemic) {
        .no => "no",
        .yes => "yes",
        .unknown => "unknown",
    };
    try w.print("- Systemic infrastructure failure: `{s}`\n", .{sys_label});
    switch (analysis.systemic) {
        .yes => |info| {
            try w.writeAll("- Infrastructure class: `");
            try writePlain(w, info.kind, false);
            try w.print("` on `{d}` line(s)\n", .{info.count});
            try w.writeAll("- Suggested action: resolve the shared infrastructure issue before producing a retry list.\n");
        },
        .unknown => {
            try w.writeAll("- Suggested action: make the logs in the classifier notes readable; `eb-retry-list --refuse-systemic-failure` stops on them too.\n");
        },
        .no => {
            if (analysis.unfinished.len == 0) {
                try w.writeAll("- Suggested action: no retry needed.\n");
            } else {
                try w.writeAll("- Suggested action: run `eb-retry-list --result <result.json> --list <list>` to prepare a retry list.\n");
            }
        },
    }
    try w.writeByte('\n');

    try w.writeAll("## Failure signatures (eb-stack bot-classify)\n\n");
    if (analysis.signature_counts.len == 0) {
        try w.writeAll("No failure signatures were recorded (missing logs or unavailable classifier).\n\n");
    } else {
        try w.writeAll("| signature | lines |\n|---|---:|\n");
        for (analysis.signature_counts) |entry| {
            try w.writeAll("| ");
            try writePlain(w, entry.key, true);
            try w.print(" | {d} |\n", .{entry.count});
        }
        try w.writeByte('\n');
    }

    if (analysis.classify_errors.len > 0) {
        try w.writeAll("Classifier notes:\n");
        const shown_err_count = @min(analysis.classify_errors.len, 5);
        for (analysis.classify_errors[0..shown_err_count]) |note| {
            // The note already quotes the path in backticks. Strip controls so a
            // path cannot break the line, and leave those backticks in place.
            try w.writeAll("- ");
            for (note) |c| try w.writeByte(if (c < 0x20 or c == 0x7f) ' ' else c);
            try w.writeByte('\n');
        }
        if (analysis.classify_errors.len > 5) {
            try w.print("- and {d} more classification error(s)\n", .{analysis.classify_errors.len - 5});
        }
        try w.writeByte('\n');
    }

    try w.writeAll("## Actionable lines\n\n");
    if (analysis.unfinished.len == 0) {
        try w.writeAll("All lines succeeded.\n");
        return aw.toOwnedSlice();
    }

    const shown_lines = @min(analysis.unfinished.len, max_lines);
    for (analysis.unfinished[0..shown_lines], 0..) |line_idx, i| {
        const line = parsed.lines[line_idx];
        try w.print("{d}. `", .{i + 1});
        try writePlain(w, line.easyconfig, false);
        try w.writeAll("` status=`");
        try writePlain(w, line.status, false);
        try w.writeAll("` phase=`");
        try writePlain(w, line.phase, false);
        try w.writeAll("` unit=`");
        try writePlain(w, line.unit, false);
        try w.writeByte('`');
        if (line.exit_code) |code| {
            try w.print(" exit=`{d}`", .{code});
        }
        try w.writeByte('\n');
        if (line.note) |note| {
            try w.writeAll("   - note: `");
            try writePlain(w, note, false);
            try w.writeAll("`\n");
        }
        if (line.log) |log_path| {
            try w.writeAll("   - log: `");
            try writePlain(w, log_path, false);
            try w.writeAll("`\n");
            if (try logTail(gpa, log_path, log_tail_lines)) |tail| {
                defer gpa.free(tail);
                try w.writeAll("   - log tail: `");
                try writePlain(w, tail, false);
                try w.writeAll("`\n");
            }
        }
    }
    if (analysis.unfinished.len > max_lines) {
        try w.print("\nOnly the first {d} unfinished line(s) are shown.\n", .{max_lines});
    }

    return aw.toOwnedSlice();
}

fn logTail(gpa: Allocator, path: []const u8, max_count: usize) Allocator.Error!?[]u8 {
    const text = eb.readTextFile(gpa, path, 64 << 20) catch return null;
    defer gpa.free(text);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);

    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        var slice = text[pos..nl];
        if (slice.len > 0 and slice[slice.len - 1] == '\r') {
            slice = slice[0 .. slice.len - 1];
        }
        if (std.mem.trim(u8, slice, " \t\r\x0b\x0c").len > 0) {
            try lines.append(gpa, slice);
        }
        pos = if (nl < text.len) nl + 1 else text.len;
    }

    if (lines.items.len == 0) return null;
    const start = if (lines.items.len > max_count) lines.items.len - max_count else 0;
    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(gpa);
    for (lines.items[start..], 0..) |line, i| {
        if (i > 0) try joined.appendSlice(gpa, " || ");
        try joined.appendSlice(gpa, line);
    }
    return try joined.toOwnedSlice(gpa);
}

fn reqArray(
    arena: Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    what: []const u8,
) Allocator.Error!union(enum) { ok: []const std.json.Value, err: []u8 } {
    const val = obj.get(key) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s} is missing `{s}`", .{ what, key }) };
    };
    return switch (val) {
        .array => |arr| .{ .ok = arr.items },
        else => .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be an array", .{ what, key }) },
    };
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
    const n = eb.jsonAsI64(val) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}.{s} must be an integer", .{ what, key }) };
    };
    return .{ .ok = n };
}

test "parseResult requires kind result" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"kind\":\"plan\",\"schema_version\":1}", .{ .parse_numbers = false });
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    switch (try parseResult(arena_state.allocator(), parsed.value)) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "expected kind `result`") != null),
    }
}

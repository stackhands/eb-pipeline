//! Build an `eb-stack stack shard --weights` TSV from observed `eb-pipeline`
//! run durations (parity port of `src/bin/eb-shard-weights.rs`).
const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const env_mod = zc.env;
const sys = zc.sys;
const fsx = zc.fsx;

const Allocator = std.mem.Allocator;
const help_text: []const u8 = @embedFile("eb_shard_weights_help");

const Mode = enum {
    max,
    latest,
    mean,
};

const Args = struct {
    results: [][]const u8,
    summaries: [][]const u8,
    log_root: ?[]const u8,
    last: ?usize,
    target: ?[]const u8,
    existing: ?[]const u8,
    min_samples: usize,
    mode: Mode,
    out: ?[]const u8,

    fn deinit(self: *Args, gpa: Allocator) void {
        gpa.free(self.results);
        gpa.free(self.summaries);
    }
};

const Observation = struct {
    module: []u8,
    seconds: f64,
    ended_at: []u8,
    seq: usize,
};

const PackageSummary = struct {
    easyconfig: []const u8,
    module: ?[]const u8,
    unit: []const u8,
    phase: []const u8,
    status: []const u8,
    duration_seconds: ?f64,
    log: []const u8,
};

const TargetSummary = struct {
    name: []const u8,
    ended_at: []const u8,
    exit_code: i32,
    packages: []PackageSummary,
};

const Summary = struct {
    schema_version: u32,
    targets: []TargetSummary,
};

const max_weight_seconds: f64 = @floatFromInt(std.math.maxInt(u64));
const two_pow_64_f64: f64 = 18446744073709551616.0;
const two_pow_64_digits: []const u8 = "18446744073709551616";

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const argv = init.args.toSlice(gpa) catch {
        eb.logLine("eb-shard-weights: out of memory");
        return eb.usage_exit;
    };
    defer gpa.free(argv);

    const env_map = env_mod.Env.fromEnvp(init.environ.block.slice.ptr);

    return runMain(gpa, argv[1..], env_map) catch |err| {
        eb.logPrint("eb-shard-weights: internal error: {s}", .{@errorName(err)});
        return eb.usage_exit;
    };
}

fn failMsg(msg: []const u8) u8 {
    eb.logPrint("eb-shard-weights: {s}", .{msg});
    return eb.usage_exit;
}

const ParseOutcome = union(enum) {
    ok: Args,
    early_exit: u8,
    err: []u8,
};

fn isValueFlag(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "--result") or
        std.mem.eql(u8, flag, "--summary") or
        std.mem.eql(u8, flag, "--log-root") or
        std.mem.eql(u8, flag, "--last") or
        std.mem.eql(u8, flag, "--target") or
        std.mem.eql(u8, flag, "--existing") or
        std.mem.eql(u8, flag, "--min-samples") or
        std.mem.eql(u8, flag, "--mode") or
        std.mem.eql(u8, flag, "--out");
}

fn parseArgs(gpa: Allocator, words: []const []const u8, env_map: env_mod.Env) !ParseOutcome {
    var results: std.ArrayList([]const u8) = .empty;
    errdefer results.deinit(gpa);
    var summaries: std.ArrayList([]const u8) = .empty;
    errdefer summaries.deinit(gpa);
    var log_root: ?[]const u8 = null;
    var last: ?usize = null;
    var target: ?[]const u8 = null;
    var existing: ?[]const u8 = null;
    var min_samples: ?usize = null;
    var mode: ?Mode = null;
    var out: ?[]const u8 = null;

    var idx: usize = 0;
    while (idx < words.len) {
        const raw = words[idx];
        idx += 1;

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (isValueFlag(fv.flag)) {
                if (fv.value.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{fv.flag}) };
                }
                if (try assignFlag(gpa, fv.flag, fv.value, &results, &summaries, &log_root, &last, &target, &existing, &min_samples, &mode, &out)) |err_msg| {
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
            const ver = "eb-shard-weights " ++ build_options.version ++ "\n";
            if (try eb.writeStdoutChecked(gpa, ver)) |err_msg| {
                return .{ .err = err_msg };
            }
            return .{ .early_exit = 0 };
        }
        if (isValueFlag(word)) {
            const val = eb.separateOsValue(words, &idx) orelse {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{word}) };
            };
            if (try assignFlag(gpa, word, val, &results, &summaries, &log_root, &last, &target, &existing, &min_samples, &mode, &out)) |err_msg| {
                return .{ .err = err_msg };
            }
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
    }

    if (results.items.len == 0 and summaries.items.len == 0 and log_root == null) {
        if (eb.envValue(env_map, "EB_PIPELINE_RESULT")) |env_res| {
            try results.append(gpa, env_res);
        }
    }
    if (target == null) {
        target = eb.envValue(env_map, "EB_PIPELINE_TARGET");
    }

    if (results.items.len == 0 and summaries.items.len == 0 and log_root == null) {
        return .{ .err = try gpa.dupe(u8, "--result, --summary or --log-root is required") };
    }
    if (last != null and log_root == null) {
        return .{ .err = try gpa.dupe(u8, "--last requires --log-root") };
    }

    return .{ .ok = .{
        .results = try results.toOwnedSlice(gpa),
        .summaries = try summaries.toOwnedSlice(gpa),
        .log_root = log_root,
        .last = last,
        .target = target,
        .existing = existing,
        .min_samples = min_samples orelse 1,
        .mode = mode orelse .max,
        .out = out,
    } };
}

fn assignOnceSlice(gpa: Allocator, slot: *?[]const u8, flag: []const u8, value: []const u8) !?[]u8 {
    if (slot.* != null) return try std.fmt.allocPrint(gpa, "{s} was given twice", .{flag});
    slot.* = value;
    return null;
}

fn parseU16Flag(gpa: Allocator, flag: []const u8, raw: []const u8) !union(enum) { ok: usize, err: []u8 } {
    if (raw.len == 0 or raw[0] == '+' or raw[0] == '-') {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} `{s}` must be an integer from 1 to 65535", .{ flag, raw }) };
    }
    const n = std.fmt.parseInt(u16, raw, 10) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} `{s}` must be an integer from 1 to 65535", .{ flag, raw }) };
    };
    if (n == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be at least 1", .{flag}) };
    }
    return .{ .ok = n };
}

fn assignFlag(
    gpa: Allocator,
    flag: []const u8,
    value: []const u8,
    results: *std.ArrayList([]const u8),
    summaries: *std.ArrayList([]const u8),
    log_root: *?[]const u8,
    last: *?usize,
    target: *?[]const u8,
    existing: *?[]const u8,
    min_samples: *?usize,
    mode: *?Mode,
    out: *?[]const u8,
) !?[]u8 {
    if (std.mem.eql(u8, flag, "--result")) {
        try results.append(gpa, value);
        return null;
    }
    if (std.mem.eql(u8, flag, "--summary")) {
        try summaries.append(gpa, value);
        return null;
    }
    if (std.mem.eql(u8, flag, "--log-root")) {
        return assignOnceSlice(gpa, log_root, flag, value);
    }
    if (std.mem.eql(u8, flag, "--target")) {
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        return assignOnceSlice(gpa, target, flag, s);
    }
    if (std.mem.eql(u8, flag, "--existing")) {
        return assignOnceSlice(gpa, existing, flag, value);
    }
    if (std.mem.eql(u8, flag, "--out")) {
        return assignOnceSlice(gpa, out, flag, value);
    }
    if (std.mem.eql(u8, flag, "--min-samples")) {
        if (min_samples.* != null) return try std.fmt.allocPrint(gpa, "{s} was given twice", .{flag});
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        switch (try parseU16Flag(gpa, "--min-samples", s)) {
            .ok => |n| {
                min_samples.* = n;
                return null;
            },
            .err => |msg| return msg,
        }
    }
    if (std.mem.eql(u8, flag, "--last")) {
        if (last.* != null) return try std.fmt.allocPrint(gpa, "{s} was given twice", .{flag});
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        switch (try parseU16Flag(gpa, "--last", s)) {
            .ok => |n| {
                last.* = n;
                return null;
            },
            .err => |msg| return msg,
        }
    }
    if (std.mem.eql(u8, flag, "--mode")) {
        if (mode.* != null) return try std.fmt.allocPrint(gpa, "{s} was given twice", .{flag});
        const s = switch (try eb.osToString(gpa, value)) {
            .ok => |ok| ok,
            .err => |msg| return msg,
        };
        if (std.mem.eql(u8, s, "max")) {
            mode.* = .max;
        } else if (std.mem.eql(u8, s, "latest")) {
            mode.* = .latest;
        } else if (std.mem.eql(u8, s, "mean")) {
            mode.* = .mean;
        } else {
            return try std.fmt.allocPrint(gpa, "unknown mode `{s}`; expected max, latest or mean", .{s});
        }
        return null;
    }
    unreachable;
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
    for (args.summaries) |p| try alias_inputs.append(gpa, .{ .option = "--summary", .path = p });
    if (args.existing) |p| try alias_inputs.append(gpa, .{ .option = "--existing", .path = p });
    if (try eb.refuseOutputAlias(gpa, "--out", args.out, alias_inputs.items)) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }

    var weights: std.StringHashMapUnmanaged(u64) = .empty;
    defer {
        var it = weights.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        weights.deinit(gpa);
    }

    if (args.existing) |existing_path| {
        if (try readExisting(gpa, existing_path, &weights)) |err_msg| {
            defer gpa.free(err_msg);
            return failMsg(err_msg);
        }
    }

    var observations: std.ArrayList(Observation) = .empty;
    defer {
        for (observations.items) |obs| {
            gpa.free(obs.module);
            gpa.free(obs.ended_at);
        }
        observations.deinit(gpa);
    }

    var seq: usize = 0;
    var target_matched = args.target == null;

    for (args.results) |path| {
        switch (try collectResult(gpa, path, args.target, &observations, &seq)) {
            .ok => |m| target_matched = target_matched or m,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        }
    }

    for (args.summaries) |path| {
        var doc = switch (try eb.readJsonOutput(gpa, path, "eb-pipeline run")) {
            .ok => |v| v,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        };
        defer {
            doc.parsed.deinit();
            gpa.free(doc.bytes);
        }
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const s = switch (try parseSummaryJson(arena, doc.parsed.value, path, false)) {
            .ok => |sum| sum,
            .err => |msg| return failMsg(msg),
        };
        switch (try collectSummary(gpa, &s, path, args.target, &observations, &seq)) {
            .ok => |m| target_matched = target_matched or m,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        }
    }

    if (args.log_root) |root| {
        const last_n = args.last orelse 10;
        const dirs = switch (try listLogRootRuns(gpa, root, args.target, last_n)) {
            .ok => |d| d,
            .err => |msg| {
                defer gpa.free(msg);
                return failMsg(msg);
            },
        };
        defer {
            for (dirs) |d| gpa.free(d);
            gpa.free(dirs);
        }

        // `listLogRootRuns` returns newest first; iterate chronologically.
        var ri = dirs.len;
        while (ri > 0) {
            ri -= 1;
            const run_dir = dirs[ri];
            const sum_path = try std.fs.path.join(gpa, &.{ run_dir, "summary.json" });
            defer gpa.free(sum_path);

            const exists = if (fsx.statAt(fsx.cwd, sum_path, true)) |_| true else |err| switch (err) {
                error.NotFound => false,
                else => true,
            };
            if (!exists) continue;

            const text = eb.readTextFile(gpa, sum_path, 256 << 20) catch |err| {
                const detail: []u8 = switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
                    error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
                    else => |sys_err| try eb.formatOsError(gpa, sys_err),
                };
                defer gpa.free(detail);
                const shown = try eb.displayLossy(gpa, sum_path);
                defer gpa.free(shown);
                const msg = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail });
                defer gpa.free(msg);
                return failMsg(msg);
            };
            defer gpa.free(text);

            var parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{
                .parse_numbers = false,
                .duplicate_field_behavior = .use_last,
            }) catch |err| {
                const shown = try eb.displayLossy(gpa, sum_path);
                defer gpa.free(shown);
                const msg = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ shown, @errorName(err) });
                defer gpa.free(msg);
                return failMsg(msg);
            };
            defer parsed.deinit();

            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var sum = switch (try parseSummaryJson(arena, parsed.value, sum_path, true)) {
                .ok => |s| s,
                .err => |msg| return failMsg(msg),
            };
            if (args.target) |want| {
                var kept: std.ArrayList(TargetSummary) = .empty;
                for (sum.targets) |t| {
                    if (std.mem.eql(u8, t.name, want)) try kept.append(arena, t);
                }
                if (kept.items.len == 0) {
                    const shown = try eb.displayLossy(gpa, sum_path);
                    defer gpa.free(shown);
                    const msg = try std.fmt.allocPrint(gpa, "{s} has no target `{s}`", .{ shown, want });
                    defer gpa.free(msg);
                    return failMsg(msg);
                }
                sum.targets = kept.items;
            }
            switch (try collectSummary(gpa, &sum, sum_path, args.target, &observations, &seq)) {
                .ok => |m| target_matched = target_matched or m,
                .err => |msg| {
                    defer gpa.free(msg);
                    return failMsg(msg);
                },
            }
        }
    }

    if (!target_matched) {
        const msg = try std.fmt.allocPrint(gpa, "no input data matched target `{s}`", .{args.target orelse ""});
        defer gpa.free(msg);
        return failMsg(msg);
    }

    if (args.min_samples > 1) {
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        defer counts.deinit(gpa);
        for (observations.items) |obs| {
            const gop = try counts.getOrPut(gpa, obs.module);
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        }
        var write_idx: usize = 0;
        for (observations.items) |obs| {
            if ((counts.get(obs.module) orelse 0) >= args.min_samples) {
                observations.items[write_idx] = obs;
                write_idx += 1;
            } else {
                gpa.free(obs.module);
                gpa.free(obs.ended_at);
            }
        }
        observations.items.len = write_idx;
    }

    try mergeWeights(gpa, &weights, observations.items, args.mode);

    const WeightEntry = struct { module: []const u8, secs: u64 };
    var sorted: std.ArrayList(WeightEntry) = .empty;
    defer sorted.deinit(gpa);
    var wit = weights.iterator();
    while (wit.next()) |e| {
        try sorted.append(gpa, .{ .module = e.key_ptr.*, .secs = e.value_ptr.* });
    }
    std.mem.sort(WeightEntry, sorted.items, {}, struct {
        fn less(_: void, a: WeightEntry, b: WeightEntry) bool {
            return std.mem.order(u8, a.module, b.module) == .lt;
        }
    }.less);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    for (sorted.items) |entry| {
        try aw.writer.print("{s}\t{d}\n", .{ entry.module, entry.secs });
    }
    const text = aw.written();

    if (args.out) |out_path| {
        if (!std.mem.eql(u8, out_path, "-")) {
            if (try eb.writeAtomic(gpa, out_path, text)) |err_msg| {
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

    if (try eb.writeStdoutChecked(gpa, text)) |err_msg| {
        defer gpa.free(err_msg);
        return failMsg(err_msg);
    }
    return 0;
}

fn readExisting(
    gpa: Allocator,
    path: []const u8,
    out: *std.StringHashMapUnmanaged(u64),
) !?[]u8 {
    const shown = try eb.displayLossy(gpa, path);
    defer gpa.free(shown);

    const text = eb.readTextFile(gpa, path, 64 << 20) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        defer gpa.free(detail);
        return try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail });
    };
    defer gpa.free(text);

    var first_lines: std.StringHashMapUnmanaged(usize) = .empty;
    defer first_lines.deinit(gpa);

    var pos: usize = 0;
    var line_no: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        var raw = text[pos..nl];
        if (raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];
        pos = if (nl < text.len) nl + 1 else text.len;
        line_no += 1;

        const line = std.mem.trim(u8, raw, " \t\r\x0b\x0c");
        if (line.len == 0 or line[0] == '#') continue;

        const split = splitTabOrWs(line) orelse {
            return try std.fmt.allocPrint(gpa, "{s} line {d}: expected module<TAB>seconds, got `{s}`", .{ shown, line_no, line });
        };
        const module = std.mem.trim(u8, split.left, " \t\r\x0b\x0c");
        const seconds_text = std.mem.trim(u8, split.right, " \t\r\x0b\x0c");

        const secs = std.fmt.parseFloat(f64, seconds_text) catch {
            return try std.fmt.allocPrint(gpa, "{s} line {d}: `{s}` is not a number of seconds", .{ shown, line_no, seconds_text });
        };
        const weight = switch (existingWeightSeconds(seconds_text, secs)) {
            .ok => |w| w,
            .err => |err| switch (err) {
                .invalid => return try std.fmt.allocPrint(gpa, "{s} line {d}: `{s}` is not a number of seconds", .{ shown, line_no, seconds_text }),
                .too_large => return try std.fmt.allocPrint(gpa, "{s} line {d}: `{s}` exceeds {d} seconds", .{ shown, line_no, seconds_text, std.math.maxInt(u64) }),
            },
        };

        if (first_lines.get(module)) |first| {
            return try std.fmt.allocPrint(gpa, "{s} line {d}: module `{s}` was already set on line {d}", .{ shown, line_no, module, first });
        }
        const mod_owned = try gpa.dupe(u8, module);
        errdefer gpa.free(mod_owned);
        try first_lines.put(gpa, mod_owned, line_no);
        try out.put(gpa, mod_owned, weight);
    }
    return null;
}

fn splitTabOrWs(line: []const u8) ?struct { left: []const u8, right: []const u8 } {
    if (std.mem.indexOfScalar(u8, line, '\t')) |idx| {
        return .{ .left = line[0..idx], .right = line[idx + 1 ..] };
    }
    for (line, 0..) |c, idx| {
        if (c == ' ' or c == '\r' or c == '\x0b' or c == '\x0c') {
            return .{ .left = line[0..idx], .right = line[idx + 1 ..] };
        }
    }
    return null;
}

fn collectResult(
    gpa: Allocator,
    path: []const u8,
    target_filter: ?[]const u8,
    out: *std.ArrayList(Observation),
    seq: *usize,
) !union(enum) { ok: bool, err: []u8 } {
    const shown = try eb.displayLossy(gpa, path);
    defer gpa.free(shown);

    var doc = switch (try eb.readJsonOutput(gpa, path, "eb-pipeline run")) {
        .ok => |v| v,
        .err => |msg| return .{ .err = msg },
    };
    defer {
        doc.parsed.deinit();
        gpa.free(doc.bytes);
    }

    const obj = switch (doc.parsed.value) {
        .object => |o| o,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be a JSON object", .{shown}) },
    };

    const kind_val = obj.get("kind") orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) };
    };
    const kind = switch (kind_val) {
        .string => |s| s,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) },
    };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: expected kind `result`, found `{s}`", .{ shown, kind }) };
    }

    if (target_filter) |want| {
        const tgt_val = obj.get("target") orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `target`", .{shown}) };
        };
        const got = switch (tgt_val) {
            .string => |s| s,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `target`", .{shown}) },
        };
        if (!std.mem.eql(u8, got, want)) return .{ .ok = false };
    }

    const ended_at: []const u8 = if (obj.get("ended_at")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";

    const lines_val = obj.get("lines") orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `lines` must be an array", .{shown}) };
    };
    const lines = switch (lines_val) {
        .array => |arr| arr.items,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `lines` must be an array", .{shown}) },
    };

    for (lines, 0..) |item, i| {
        const line = switch (item) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}] must be an object", .{ shown, i }) },
        };
        const phase: []const u8 = if (line.get("phase")) |v| switch (v) {
            .string => |s| s,
            else => "",
        } else "";
        const status: []const u8 = if (line.get("status")) |v| switch (v) {
            .string => |s| s,
            else => "",
        } else "";
        if (!std.mem.eql(u8, phase, "build") or !std.mem.eql(u8, status, "success")) {
            continue;
        }

        const dur_val = line.get("duration_seconds") orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].duration_seconds must be a non-negative number", .{ shown, i }) };
        };
        const secs = eb.jsonAsF64(dur_val) orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].duration_seconds must be a non-negative number", .{ shown, i }) };
        };
        switch (eb.checkedDurationSeconds(secs, max_weight_seconds)) {
            .ok => {},
            .err => |err| switch (err) {
                .invalid => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].duration_seconds must be a non-negative number", .{ shown, i }) },
                .too_large => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].duration_seconds exceeds {d} seconds", .{ shown, i, std.math.maxInt(u64) }) },
            },
        }

        const ec_val = line.get("easyconfig") orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].easyconfig must be a string", .{ shown, i }) };
        };
        const ec = switch (ec_val) {
            .string => |s| s,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: lines[{d}].easyconfig must be a string", .{ shown, i }) },
        };

        const module = try moduleKey(gpa, null, ec);
        errdefer gpa.free(module);
        const ended_owned = try gpa.dupe(u8, ended_at);
        errdefer gpa.free(ended_owned);
        seq.* += 1;
        try out.append(gpa, .{
            .module = module,
            .seconds = secs,
            .ended_at = ended_owned,
            .seq = seq.*,
        });
    }
    return .{ .ok = true };
}

fn parseSummaryJson(
    arena: Allocator,
    v: std.json.Value,
    path: []const u8,
    strict_schema_version: bool,
) !union(enum) { ok: Summary, err: []u8 } {
    const shown = try eb.displayLossy(arena, path);
    const obj = switch (v) {
        .object => |o| o,
        else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: not a JSON object", .{shown}) },
    };

    const kind_val = obj.get("kind") orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing string `kind`", .{shown}) };
    };
    const kind = switch (kind_val) {
        .string => |s| s,
        else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing string `kind`", .{shown}) },
    };
    if (!std.mem.eql(u8, kind, "summary")) {
        if (strict_schema_version) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: kind `{s}` is not `summary`", .{ shown, kind }) };
        }
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: expected kind `summary`, found `{s}`", .{ shown, kind }) };
    }

    const sv_val = obj.get("schema_version") orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing integer `schema_version`", .{shown}) };
    };
    const sv_u64 = eb.jsonAsU64(sv_val) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing integer `schema_version`", .{shown}) };
    };
    if (strict_schema_version and sv_u64 != 1) {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: schema_version {d} is not 1", .{ shown, sv_u64 }) };
    }
    if (sv_u64 > std.math.maxInt(u32)) {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: invalid `schema_version`", .{shown}) };
    }

    // Validate required top-level Summary fields matching `serde_json::from_value::<Summary>`.
    for ([_][]const u8{ "tool", "site", "run", "updated_at", "status" }) |field| {
        const fv = obj.get(field) orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `{s}`", .{ shown, field }) };
        };
        if (fv != .string) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `{s}` must be a string", .{ shown, field }) };
        }
    }
    const exit_val = obj.get("exit_code") orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `exit_code`", .{shown}) };
    };
    if (eb.jsonAsI64(exit_val) == null) {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `exit_code` must be an integer", .{shown}) };
    }

    const targets_val = obj.get("targets") orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `targets`", .{shown}) };
    };
    const raw_targets = switch (targets_val) {
        .array => |arr| arr.items,
        else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `targets` must be an array", .{shown}) },
    };

    var targets: std.ArrayList(TargetSummary) = .empty;
    for (raw_targets) |t_val| {
        const t_obj = switch (t_val) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: target entry must be an object", .{shown}) },
        };
        for ([_][]const u8{ "name", "command", "build_type", "run_id", "list", "log_dir", "started_at", "ended_at", "status" }) |field| {
            const fv = t_obj.get(field) orelse {
                return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `{s}`", .{ shown, field }) };
            };
            if (fv != .string) {
                return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `{s}` must be a string", .{ shown, field }) };
            }
        }
        const t_dur = t_obj.get("duration_seconds") orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `duration_seconds`", .{shown}) };
        };
        if (eb.jsonAsF64(t_dur) == null) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `duration_seconds` must be a number", .{shown}) };
        }
        const t_exit_val = t_obj.get("exit_code") orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `exit_code`", .{shown}) };
        };
        const t_exit_i64 = eb.jsonAsI64(t_exit_val) orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `exit_code` must be an integer", .{shown}) };
        };
        if (t_exit_i64 < std.math.minInt(i32) or t_exit_i64 > std.math.maxInt(i32)) {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `exit_code` out of range", .{shown}) };
        }
        if (t_obj.get("counts")) |cv| {
            if (cv != .object) return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `counts` must be an object", .{shown}) };
        } else {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `counts`", .{shown}) };
        }
        if (t_obj.get("phases")) |pv| {
            if (pv != .array) return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `phases` must be an array", .{shown}) };
        } else {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `phases`", .{shown}) };
        }

        const pkgs_val = t_obj.get("packages") orelse {
            return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `packages`", .{shown}) };
        };
        const raw_pkgs = switch (pkgs_val) {
            .array => |arr| arr.items,
            else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `packages` must be an array", .{shown}) },
        };

        var pkgs: std.ArrayList(PackageSummary) = .empty;
        for (raw_pkgs) |p_val| {
            const p_obj = switch (p_val) {
                .object => |o| o,
                else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: package entry must be an object", .{shown}) },
            };
            for ([_][]const u8{ "easyconfig", "unit", "phase", "status", "log" }) |field| {
                const fv = p_obj.get(field) orelse {
                    return .{ .err = try std.fmt.allocPrint(arena, "{s}: missing field `{s}`", .{ shown, field }) };
                };
                if (fv != .string) {
                    return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `{s}` must be a string", .{ shown, field }) };
                }
            }
            const mod_opt: ?[]const u8 = if (p_obj.get("module")) |mv| switch (mv) {
                .null => null,
                .string => |s| s,
                else => return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `module` must be a string", .{shown}) },
            } else null;

            const dur_opt: ?f64 = if (p_obj.get("duration_seconds")) |dv| switch (dv) {
                .null => null,
                else => eb.jsonAsF64(dv) orelse {
                    return .{ .err = try std.fmt.allocPrint(arena, "{s}: field `duration_seconds` must be a number", .{shown}) };
                },
            } else null;

            try pkgs.append(arena, .{
                .easyconfig = p_obj.get("easyconfig").?.string,
                .module = mod_opt,
                .unit = p_obj.get("unit").?.string,
                .phase = p_obj.get("phase").?.string,
                .status = p_obj.get("status").?.string,
                .duration_seconds = dur_opt,
                .log = p_obj.get("log").?.string,
            });
        }

        try targets.append(arena, .{
            .name = t_obj.get("name").?.string,
            .ended_at = t_obj.get("ended_at").?.string,
            .exit_code = @intCast(t_exit_i64),
            .packages = pkgs.items,
        });
    }

    return .{ .ok = .{
        .schema_version = @intCast(sv_u64),
        .targets = targets.items,
    } };
}

fn collectSummary(
    gpa: Allocator,
    s: *const Summary,
    path: []const u8,
    target_filter: ?[]const u8,
    out: *std.ArrayList(Observation),
    seq: *usize,
) !union(enum) { ok: bool, err: []u8 } {
    const shown = try eb.displayLossy(gpa, path);
    defer gpa.free(shown);

    var matched = target_filter == null;
    for (s.targets, 0..) |t, target_index| {
        if (target_filter) |want| {
            if (!std.mem.eql(u8, t.name, want)) continue;
            matched = true;
        }
        for (t.packages, 0..) |p, package_index| {
            if (!std.mem.eql(u8, p.phase, "build") or !std.mem.eql(u8, p.status, "success")) {
                continue;
            }
            const secs = p.duration_seconds orelse {
                return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "{s}: targets[{d}].packages[{d}].duration_seconds must be a non-negative number",
                    .{ shown, target_index, package_index },
                ) };
            };
            switch (eb.checkedDurationSeconds(secs, max_weight_seconds)) {
                .ok => {},
                .err => |err| switch (err) {
                    .invalid => return .{ .err = try std.fmt.allocPrint(
                        gpa,
                        "{s}: targets[{d}].packages[{d}].duration_seconds must be a non-negative number",
                        .{ shown, target_index, package_index },
                    ) },
                    .too_large => return .{ .err = try std.fmt.allocPrint(
                        gpa,
                        "{s}: targets[{d}].packages[{d}].duration_seconds exceeds {d} seconds",
                        .{ shown, target_index, package_index, std.math.maxInt(u64) },
                    ) },
                },
            }

            const module = try moduleKey(gpa, p.module, p.easyconfig);
            errdefer gpa.free(module);
            const ended_owned = try gpa.dupe(u8, t.ended_at);
            errdefer gpa.free(ended_owned);
            seq.* += 1;
            try out.append(gpa, .{
                .module = module,
                .seconds = secs,
                .ended_at = ended_owned,
                .seq = seq.*,
            });
        }
    }
    return .{ .ok = matched };
}

fn listLogRootRuns(
    gpa: Allocator,
    log_root: []const u8,
    target: ?[]const u8,
    last: usize,
) !union(enum) { ok: [][]u8, err: []u8 } {
    const dir_fd = fsx.openDir(fsx.cwd, log_root, true) catch |err| switch (err) {
        error.NotFound => return .{ .ok = try gpa.alloc([]u8, 0) },
        else => {
            const os_err = try eb.formatOsError(gpa, err);
            defer gpa.free(os_err);
            const shown = try eb.displayLossy(gpa, log_root);
            defer gpa.free(shown);
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ shown, os_err }) };
        },
    };
    defer sys.close(dir_fd);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }

    var dents: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(dir_fd, &dents, dents.len);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            const os_err = try eb.formatErrno(gpa, e);
            defer gpa.free(os_err);
            const shown = try eb.displayLossy(gpa, log_root);
            defer gpa.free(shown);
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ shown, os_err }) };
        }
        if (rc == 0) break;

        var pos: usize = 0;
        while (pos < rc) {
            const rec = fsx.direntAt(&dents, pos, rc) catch break;
            pos = rec.next;
            if (!eb.isLogStamp(rec.name)) continue;
            const is_dir = if (rec.type == linux.DT.DIR)
                true
            else if (rec.type == linux.DT.UNKNOWN) blk: {
                const st = fsx.statAt(dir_fd, rec.name, false) catch break :blk false;
                break :blk st.isDir();
            } else false;
            if (!is_dir) continue;
            try names.append(gpa, try gpa.dupe(u8, rec.name));
        }
    }

    std.mem.sort([]u8, names.items, {}, struct {
        fn desc(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .gt;
        }
    }.desc);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }

    for (names.items) |run_name| {
        if (out.items.len >= last) break;
        const run_dir = try std.fs.path.join(gpa, &.{ log_root, run_name });
        errdefer gpa.free(run_dir);
        if (target) |t| {
            const tgt_dir = try std.fs.path.join(gpa, &.{ run_dir, t });
            defer gpa.free(tgt_dir);
            const has_tgt = if (fsx.statAt(fsx.cwd, tgt_dir, true)) |st| st.isDir() else |_| false;
            if (!has_tgt) {
                gpa.free(run_dir);
                continue;
            }
        }
        try out.append(gpa, run_dir);
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn moduleKey(gpa: Allocator, module: ?[]const u8, easyconfig: []const u8) Allocator.Error![]u8 {
    if (module) |m| {
        if (m.len > 0) return gpa.dupe(u8, m);
    }
    if (try eb.moduleRel(gpa, easyconfig)) |rel| {
        return rel;
    }
    const base = if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |idx|
        easyconfig[idx + 1 ..]
    else
        easyconfig;
    return gpa.dupe(u8, base);
}

fn ceilSeconds(secs: f64) u64 {
    return @max(@as(u64, @intFromFloat(@ceil(secs))), 1);
}

fn existingWeightSeconds(text: []const u8, secs: f64) union(enum) { ok: u64, err: eb.DurationError } {
    switch (eb.checkedDurationSeconds(secs, null)) {
        .ok => {},
        .err => |err| return .{ .err = err },
    }
    if (secs < two_pow_64_f64) {
        return .{ .ok = ceilSeconds(secs) };
    }
    if (decimalWeightBelowTwoPow64(text)) |w| {
        return .{ .ok = w };
    }
    return .{ .err = .too_large };
}

fn decimalWeightBelowTwoPow64(text: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const rest = if (std.mem.startsWith(u8, trimmed, "+")) trimmed[1..] else trimmed;
    if (rest.len == 0 or rest[0] == '-') return null;

    var coeff = rest;
    var exp: i32 = 0;
    if (std.mem.indexOfAny(u8, rest, "eE")) |e_pos| {
        coeff = rest[0..e_pos];
        const exp_str = rest[e_pos + 1 ..];
        if (std.mem.indexOfAny(u8, exp_str, "eE") != null) return null;
        exp = std.fmt.parseInt(i32, exp_str, 10) catch return null;
    }

    var int_digits = coeff;
    var frac_digits: []const u8 = "";
    if (std.mem.indexOfScalar(u8, coeff, '.')) |dot| {
        int_digits = coeff[0..dot];
        frac_digits = coeff[dot + 1 ..];
        if (std.mem.indexOfScalar(u8, frac_digits, '.') != null) return null;
    }
    if (int_digits.len == 0 and frac_digits.len == 0) return null;
    for (int_digits) |c| if (!std.ascii.isDigit(c)) return null;
    for (frac_digits) |c| if (!std.ascii.isDigit(c)) return null;

    // Collect significant digits (stripping leading zeros).
    var digits_buf: [512]u8 = undefined;
    var d_len: usize = 0;
    var saw_nonzero = false;
    var dropped_trailing_after_buf = false;
    for (int_digits) |c| {
        if (!saw_nonzero and c == '0') continue;
        saw_nonzero = true;
        if (d_len < digits_buf.len) {
            digits_buf[d_len] = c;
            d_len += 1;
        } else {
            return null;
        }
    }
    for (frac_digits) |c| {
        if (!saw_nonzero and c == '0') continue;
        saw_nonzero = true;
        if (d_len < digits_buf.len) {
            digits_buf[d_len] = c;
            d_len += 1;
        } else if (c != '0') {
            dropped_trailing_after_buf = true;
        }
    }

    if (d_len == 0) return 1;
    const digits = digits_buf[0..d_len];
    const scale: i64 = @as(i64, exp) - @as(i64, @intCast(frac_digits.len));

    if (scale >= 0) {
        if (dropped_trailing_after_buf) return null;
        const zeros: usize = std.math.cast(usize, scale) orelse return null;
        if (digits.len +| zeros > two_pow_64_digits.len) return null;
        var whole_buf: [24]u8 = undefined;
        @memcpy(whole_buf[0..digits.len], digits);
        @memset(whole_buf[digits.len .. digits.len + zeros], '0');
        const whole = whole_buf[0 .. digits.len + zeros];
        if (whole.len == two_pow_64_digits.len and std.mem.order(u8, whole, two_pow_64_digits) != .lt) {
            return null;
        }
        return std.fmt.parseInt(u64, whole, 10) catch null;
    }

    const shift: usize = std.math.cast(usize, -scale) orelse return null;
    if (shift >= digits.len) return 1;
    const split = digits.len - shift;
    const whole = digits[0..split];
    if (whole.len > two_pow_64_digits.len or
        (whole.len == two_pow_64_digits.len and std.mem.order(u8, whole, two_pow_64_digits) != .lt))
    {
        return null;
    }
    var weight = std.fmt.parseInt(u64, whole, 10) catch return null;
    var has_frac_nonzero = dropped_trailing_after_buf;
    for (digits[split..]) |c| {
        if (c != '0') {
            has_frac_nonzero = true;
            break;
        }
    }
    if (has_frac_nonzero) {
        if (weight == std.math.maxInt(u64)) return null;
        weight += 1;
    }
    return @max(weight, 1);
}

fn putOwnedWeight(gpa: Allocator, weights: *std.StringHashMapUnmanaged(u64), module: []const u8, w: u64) Allocator.Error!void {
    if (weights.getPtr(module)) |ptr| {
        ptr.* = w;
    } else {
        const key = try gpa.dupe(u8, module);
        errdefer gpa.free(key);
        try weights.put(gpa, key, w);
    }
}

fn mergeWeights(
    gpa: Allocator,
    weights: *std.StringHashMapUnmanaged(u64),
    obs: []const Observation,
    mode: Mode,
) Allocator.Error!void {
    switch (mode) {
        .max => {
            for (obs) |o| {
                const w = ceilSeconds(o.seconds);
                if (weights.getPtr(o.module)) |cur| {
                    cur.* = @max(cur.*, w);
                } else {
                    const key = try gpa.dupe(u8, o.module);
                    errdefer gpa.free(key);
                    try weights.put(gpa, key, w);
                }
            }
        },
        .latest => {
            const LatestRec = struct { ts: []const u8, seq: usize, w: u64 };
            var newest: std.StringHashMapUnmanaged(LatestRec) = .empty;
            defer newest.deinit(gpa);
            for (obs) |o| {
                const w = ceilSeconds(o.seconds);
                const replace = if (newest.get(o.module)) |prev| blk: {
                    const cmp = std.mem.order(u8, o.ended_at, prev.ts);
                    break :blk cmp == .gt or (cmp == .eq and o.seq >= prev.seq);
                } else true;
                if (replace) {
                    try newest.put(gpa, o.module, .{ .ts = o.ended_at, .seq = o.seq, .w = w });
                }
            }
            var it = newest.iterator();
            while (it.next()) |e| {
                try putOwnedWeight(gpa, weights, e.key_ptr.*, e.value_ptr.w);
            }
        },
        .mean => {
            const SumRec = struct { total: f64, count: usize };
            var sums: std.StringHashMapUnmanaged(SumRec) = .empty;
            defer sums.deinit(gpa);
            for (obs) |o| {
                const gop = try sums.getOrPut(gpa, o.module);
                if (gop.found_existing) {
                    gop.value_ptr.total += o.seconds;
                    gop.value_ptr.count += 1;
                } else {
                    gop.value_ptr.* = .{ .total = o.seconds, .count = 1 };
                }
            }
            var it = sums.iterator();
            while (it.next()) |e| {
                const avg = e.value_ptr.total / @as(f64, @floatFromInt(e.value_ptr.count));
                try putOwnedWeight(gpa, weights, e.key_ptr.*, ceilSeconds(avg));
            }
        },
    }
}

test "existingWeightSeconds matches exact u64 boundary" {
    const cases = [_]struct { text: []const u8, ok: ?u64, err: ?eb.DurationError }{
        .{ .text = "0", .ok = 1, .err = null },
        .{ .text = "0.2", .ok = 1, .err = null },
        .{ .text = "12.0", .ok = 12, .err = null },
        .{ .text = "12.1", .ok = 13, .err = null },
        .{ .text = "1e19", .ok = 10_000_000_000_000_000_000, .err = null },
        .{ .text = "18446744073709551615", .ok = std.math.maxInt(u64), .err = null },
        .{ .text = "18446744073709551614.5", .ok = std.math.maxInt(u64), .err = null },
        .{ .text = "18446744073709551615.0", .ok = std.math.maxInt(u64), .err = null },
        .{ .text = "+18446744073709551615", .ok = std.math.maxInt(u64), .err = null },
        .{ .text = "1.8446744073709551615e19", .ok = std.math.maxInt(u64), .err = null },
        .{ .text = "18446744073709551616", .ok = null, .err = .too_large },
        .{ .text = "18446744073709551616.0", .ok = null, .err = .too_large },
        .{ .text = "1e300", .ok = null, .err = .too_large },
        .{ .text = "2e19", .ok = null, .err = .too_large },
        .{ .text = "-1", .ok = null, .err = .invalid },
        .{ .text = "1e-400", .ok = 1, .err = null },
    };
    for (cases) |c| {
        const secs = try std.fmt.parseFloat(f64, c.text);
        const got = existingWeightSeconds(c.text, secs);
        if (c.ok) |want| {
            try std.testing.expectEqual(want, got.ok);
        } else {
            try std.testing.expectEqual(c.err.?, got.err);
        }
    }
}

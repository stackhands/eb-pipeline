//! `eb-retry-list`: extract the unfinished lines of a build list from a run
//! result or summary (parity port of `src/bin/eb-retry-list.rs`).
const std = @import("std");
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const easystack = @import("easystack");
const classify = @import("classify");

const Allocator = std.mem.Allocator;

const help_text = @embedFile("eb_retry_list_help");

const known_statuses = [_][]const u8{ "failed", "refused", "pending", "skipped", "unreached" };
const retryable_classes = [_][]const u8{ "interrupted", "resource", "timeout" };
const oom_mark = " may run out of memory on ";

const Args = struct {
    result: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    target: ?[]const u8 = null,
    list_path: ?[]const u8 = null,
    recorded_list: bool = false,
    statuses: ?std.StringHashMapUnmanaged(void) = null,
    out: ?[]const u8 = null,
    require_lines: bool = false,
    refuse_systemic_failure: bool = false,
    classify: bool = false,
    classes: ?std.StringHashMapUnmanaged(void) = null,
    node: ?[]const u8 = null,
    drop_oom: bool = false,
    easyconfigs: [][]const u8 = &.{},
    arches: [][]const u8 = &.{},
};

const Outcome = struct {
    status: []const u8,
    log: ?[]const u8,
    resumed: bool,
};

const OutcomeQueue = struct {
    items: std.ArrayList(Outcome) = .empty,
    head: usize = 0,

    fn push(self: *OutcomeQueue, gpa: Allocator, o: Outcome) Allocator.Error!void {
        try self.items.append(gpa, o);
    }

    fn popFront(self: *OutcomeQueue) ?Outcome {
        if (self.head >= self.items.items.len) return null;
        const item = self.items.items[self.head];
        self.head += 1;
        return item;
    }

    fn hasRemaining(self: *const OutcomeQueue) bool {
        return self.head < self.items.items.len;
    }
};

const RunOutcomes = struct {
    exit_code: i64,
    list_path: ?[]const u8,
    outcomes: std.StringHashMapUnmanaged(OutcomeQueue) = .empty,
    deselected: std.StringHashMapUnmanaged(usize) = .empty,
};

const RetryLine = struct {
    raw: []const u8,
    easyconfig: []const u8,
    args: [][]const u8,
    log: ?[]const u8,
};

const OomHit = struct {
    file: []const u8,
    required_by: [][]const u8,
    line: []const u8,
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
    const envp: zc.proc.Envp = init.environ.block.slice.ptr;

    const argv = init.args.toSlice(gpa) catch {
        eb.logLine("eb-retry-list: out of memory");
        return eb.usage_exit;
    };

    const res = run(gpa, argv[1..], env_map, envp) catch |err| {
        eb.logPrint("eb-retry-list: {s}", .{@errorName(err)});
        return eb.usage_exit;
    };
    return switch (res) {
        .exit => |code| code,
        .err => |msg| blk: {
            eb.logPrint("eb-retry-list: {s}", .{msg});
            break :blk eb.usage_exit;
        },
    };
}

fn run(gpa: Allocator, raw_args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !RunResult {
    const args = switch (try parseArgs(gpa, raw_args, env_map)) {
        .ok => |a| a,
        .exit => |code| return .{ .exit = code },
        .err => |msg| return .{ .err = msg },
    };

    if (try eb.refuseOutputAlias(gpa, "--out", args.out, &.{
        .{ .option = "--result", .path = args.result },
        .{ .option = "--summary", .path = args.summary },
        .{ .option = "--list", .path = args.list_path },
    })) |alias_err| {
        return .{ .err = alias_err };
    }

    var lines: []list_mod.ListLine = undefined;
    var recorded: RunOutcomes = undefined;
    var list_source: []const u8 = undefined;

    if (args.recorded_list) {
        recorded = switch (try readRecorded(gpa, &args)) {
            .ok => |r| r,
            .err => |e| return .{ .err = e },
        };
        const rec_list = recorded.list_path orelse {
            return .{ .err = try gpa.dupe(u8, "the selected record has no string `list`") };
        };
        if (try eb.refuseOutputAlias(gpa, "--out", args.out, &.{
            .{ .option = "--list", .path = rec_list },
        })) |alias_err| {
            return .{ .err = alias_err };
        }
        lines = switch (try readList(gpa, rec_list)) {
            .ok => |l| l,
            .err => |e| return .{ .err = e },
        };
        list_source = rec_list;
    } else {
        const lp = args.list_path.?;
        lines = switch (try readList(gpa, lp)) {
            .ok => |l| l,
            .err => |e| return .{ .err = e },
        };
        recorded = switch (try readRecorded(gpa, &args)) {
            .ok => |r| r,
            .err => |e| return .{ .err = e },
        };
        list_source = lp;
    }

    if (args.refuse_systemic_failure) {
        switch (try systemicInfrastructureFailure(gpa, env_map, envp, &recorded)) {
            .none => {},
            .found => |info| {
                return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "all {d} failed lines match infrastructure class `{s}`; fix the shared failure first, or rerun without --refuse-systemic-failure",
                    .{ info.count, info.class },
                ) };
            },
            .err => |e| return .{ .err = e },
        }
    }

    var selected = switch (try selectRetryLines(gpa, lines, &recorded, if (args.statuses) |*s| s else null)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };

    if (args.classify) {
        var classes: std.StringHashMapUnmanaged(void) = undefined;
        if (args.classes) |c| {
            classes = c;
        } else {
            classes = .empty;
            for (retryable_classes) |rc| try classes.put(gpa, rc, {});
        }
        selected = switch (try classifyRetryLines(gpa, env_map, envp, selected, &classes)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
    }

    const final_lines: [][]const u8 = if (args.node) |node| switch (try filterOom(
        gpa,
        env_map,
        envp,
        selected,
        node,
        args.drop_oom,
        args.easyconfigs,
        args.arches,
        list_source,
    )) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    } else blk: {
        var out = try gpa.alloc([]const u8, selected.len);
        for (selected, 0..) |line, i| out[i] = line.raw;
        break :blk out;
    };

    var out_text: std.ArrayList(u8) = .empty;
    for (final_lines, 0..) |line, i| {
        if (i > 0) try out_text.append(gpa, '\n');
        try out_text.appendSlice(gpa, line);
    }
    if (final_lines.len > 0) try out_text.append(gpa, '\n');

    if (args.out) |out_path| {
        if (!std.mem.eql(u8, out_path, "-")) {
            if (try eb.writeAtomic(gpa, out_path, out_text.items)) |err_msg| {
                const shown = try eb.displayLossy(gpa, out_path);
                return .{ .err = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ shown, err_msg }) };
            }
        } else {
            if (try eb.writeStdoutChecked(gpa, out_text.items)) |err_msg| return .{ .err = err_msg };
        }
    } else {
        if (try eb.writeStdoutChecked(gpa, out_text.items)) |err_msg| return .{ .err = err_msg };
    }

    if (args.require_lines and final_lines.len == 0) {
        return .{ .exit = 1 };
    }
    return .{ .exit = 0 };
}

const SystemicRes = union(enum) {
    none,
    found: struct { class: []const u8, count: usize },
    err: []u8,
};

fn systemicInfrastructureFailure(
    gpa: Allocator,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
    recorded: *const RunOutcomes,
) !SystemicRes {
    var failed: std.ArrayList(Outcome) = .empty;
    var it = recorded.outcomes.valueIterator();
    while (it.next()) |q| {
        for (q.items.items) |o| {
            if (std.mem.eql(u8, o.status, "failed")) {
                try failed.append(gpa, o);
            }
        }
    }
    if (failed.items.len < 2) return .none;

    var shared: ?[]const u8 = null;
    for (failed.items) |outcome| {
        const log_path = outcome.log orelse return .none;
        const text = eb.readTextFile(gpa, log_path, 64 << 20) catch |err| {
            const detail: []u8 = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
                error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
                else => |sys_err| try eb.formatOsError(gpa, sys_err),
            };
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s} for --refuse-systemic-failure: {s}", .{ log_path, detail }) };
        };
        const job = switch (try classify.classifyLog(gpa, env_map, envp, log_path)) {
            .ok => |j| j,
            .err => |e| return .{ .err = e },
        };
        const class = classify.infrastructureClass(&job, text) orelse return .none;
        if (shared) |existing| {
            if (!std.mem.eql(u8, existing, class)) return .none;
        } else {
            shared = class;
        }
    }
    if (shared) |c| {
        return .{ .found = .{ .class = c, .count = failed.items.len } };
    }
    return .none;
}

fn readList(gpa: Allocator, path: []const u8) !easystack.ReadResult {
    const shown = try eb.displayLossy(gpa, path);
    const lines = if (easystack.isEasystack(path)) switch (try easystack.read(gpa, path)) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    } else blk: {
        const text = eb.readTextFile(gpa, path, 64 << 20) catch |err| {
            const detail: []u8 = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
                error.InvalidUtf8 => try gpa.dupe(u8, "stream did not contain valid UTF-8"),
                else => |sys_err| try eb.formatOsError(gpa, sys_err),
            };
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read list {s}: {s}", .{ shown, detail }) };
        };
        break :blk switch (try list_mod.parseList(gpa, text)) {
            .ok => |l| l,
            .err => |e| return .{ .err = e },
        };
    };
    if (lines.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "list {s} holds no lines", .{shown}) };
    }
    return .{ .ok = lines };
}

const ParseArgsRes = union(enum) {
    ok: Args,
    exit: u8,
    err: []u8,
};

fn isValueFlag(flag: []const u8) bool {
    const flags = [_][]const u8{
        "--result", "--summary", "--target", "--list",        "--status",
        "--out",    "--class",   "--node",   "--easyconfigs", "--arch",
    };
    for (flags) |f| if (std.mem.eql(u8, flag, f)) return true;
    return false;
}

fn parseArgs(gpa: Allocator, raw_args: []const []const u8, env_map: zc.env.Env) !ParseArgsRes {
    var args: Args = .{};
    var easyconfigs: std.ArrayList([]const u8) = .empty;
    var arches: std.ArrayList([]const u8) = .empty;
    var idx: usize = 0;

    while (idx < raw_args.len) {
        const raw = raw_args[idx];
        idx += 1;

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (isValueFlag(fv.flag)) {
                if (fv.value.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{fv.flag}) };
                }
                if (try assignFlag(gpa, fv.flag, fv.value, &args, &easyconfigs, &arches)) |err_msg| {
                    return .{ .err = err_msg };
                }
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
            const ver = try std.fmt.allocPrint(gpa, "eb-retry-list {s}\n", .{build_options.version});
            if (try eb.writeStdoutChecked(gpa, ver)) |err_msg| return .{ .err = err_msg };
            return .{ .exit = 0 };
        }
        if (std.mem.eql(u8, word, "--classify")) {
            args.classify = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--recorded-list")) {
            args.recorded_list = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--require-lines")) {
            args.require_lines = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--refuse-systemic-failure")) {
            args.refuse_systemic_failure = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--drop-oom")) {
            args.drop_oom = true;
            continue;
        }
        if (isValueFlag(word)) {
            const val = eb.separateOsValue(raw_args, &idx) orelse {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} needs a value", .{word}) };
            };
            if (try assignFlag(gpa, word, val, &args, &easyconfigs, &arches)) |err_msg| {
                return .{ .err = err_msg };
            }
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
    }

    args.easyconfigs = try easyconfigs.toOwnedSlice(gpa);
    args.arches = try arches.toOwnedSlice(gpa);

    if (args.result == null and args.summary == null) {
        args.result = eb.envValue(env_map, "EB_PIPELINE_RESULT");
    }
    if (args.target == null and args.summary != null) {
        args.target = eb.envValue(env_map, "EB_PIPELINE_TARGET");
    }
    if (args.list_path == null and !args.recorded_list) {
        args.list_path = eb.envValue(env_map, "EB_PIPELINE_LIST");
    }

    if (args.result != null and args.summary != null) {
        return .{ .err = try gpa.dupe(u8, "pass either --result or --summary, not both") };
    }
    if (args.result == null and args.summary == null) {
        return .{ .err = try gpa.dupe(u8, "--result or --summary is required") };
    }
    if (args.result != null and args.target != null) {
        return .{ .err = try gpa.dupe(u8, "--target is used with --summary, not --result") };
    }
    if (args.summary != null and args.refuse_systemic_failure) {
        return .{ .err = try gpa.dupe(u8, "--refuse-systemic-failure needs --result") };
    }
    if (args.summary != null and args.target == null) {
        return .{ .err = try gpa.dupe(u8, "--target is required with --summary") };
    }

    const classify_deps = [_]struct { flag: []const u8, set: bool }{
        .{ .flag = "--class", .set = args.classes != null },
        .{ .flag = "--node", .set = args.node != null },
        .{ .flag = "--drop-oom", .set = args.drop_oom },
        .{ .flag = "--easyconfigs", .set = args.easyconfigs.len > 0 },
        .{ .flag = "--arch", .set = args.arches.len > 0 },
    };
    for (classify_deps) |d| {
        if (d.set and !args.classify) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} requires --classify", .{d.flag}) };
        }
    }
    if (args.drop_oom and args.node == null) {
        return .{ .err = try gpa.dupe(u8, "--drop-oom requires --node") };
    }
    if (args.easyconfigs.len > 0 and args.node == null) {
        return .{ .err = try gpa.dupe(u8, "--easyconfigs requires --node") };
    }
    if (args.arches.len > 0 and args.node == null) {
        return .{ .err = try gpa.dupe(u8, "--arch requires --node") };
    }
    if (args.node) |n| {
        if (try checkNode(gpa, n)) |err_msg| return .{ .err = err_msg };
    }
    if (args.list_path != null and args.recorded_list) {
        return .{ .err = try gpa.dupe(u8, "pass either --list or --recorded-list, not both") };
    }
    if (args.list_path == null and !args.recorded_list) {
        return .{ .err = try gpa.dupe(u8, "--list is required") };
    }
    return .{ .ok = args };
}

fn assignFlag(
    gpa: Allocator,
    flag: []const u8,
    val: []const u8,
    args: *Args,
    easyconfigs: *std.ArrayList([]const u8),
    arches: *std.ArrayList([]const u8),
) Allocator.Error!?[]u8 {
    if (std.mem.eql(u8, flag, "--result")) {
        if (args.result != null) return try gpa.dupe(u8, "--result was given twice");
        args.result = val;
    } else if (std.mem.eql(u8, flag, "--summary")) {
        if (args.summary != null) return try gpa.dupe(u8, "--summary was given twice");
        args.summary = val;
    } else if (std.mem.eql(u8, flag, "--target")) {
        if (args.target != null) return try gpa.dupe(u8, "--target was given twice");
        args.target = switch (try eb.osToString(gpa, val)) {
            .ok => |s| s,
            .err => |e| return e,
        };
    } else if (std.mem.eql(u8, flag, "--list")) {
        if (args.list_path != null) return try gpa.dupe(u8, "--list was given twice");
        args.list_path = val;
    } else if (std.mem.eql(u8, flag, "--out")) {
        if (args.out != null) return try gpa.dupe(u8, "--out was given twice");
        args.out = val;
    } else if (std.mem.eql(u8, flag, "--node")) {
        if (args.node != null) return try gpa.dupe(u8, "--node was given twice");
        args.node = switch (try eb.osToString(gpa, val)) {
            .ok => |s| s,
            .err => |e| return e,
        };
    } else if (std.mem.eql(u8, flag, "--easyconfigs")) {
        try easyconfigs.append(gpa, val);
    } else if (std.mem.eql(u8, flag, "--arch")) {
        const s = switch (try eb.osToString(gpa, val)) {
            .ok => |v| v,
            .err => |e| return e,
        };
        try arches.append(gpa, s);
    } else if (std.mem.eql(u8, flag, "--class")) {
        const text = switch (try eb.osToString(gpa, val)) {
            .ok => |v| v,
            .err => |e| return e,
        };
        if (args.classes == null) args.classes = .empty;
        var any = false;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |part| {
            const cls = list_mod.trimUnicode(part);
            if (cls.len == 0) return try gpa.dupe(u8, "--class needs a class name");
            try args.classes.?.put(gpa, cls, {});
            any = true;
        }
        if (!any) return try gpa.dupe(u8, "--class needs a class name");
    } else if (std.mem.eql(u8, flag, "--status")) {
        const text = switch (try eb.osToString(gpa, val)) {
            .ok => |v| v,
            .err => |e| return e,
        };
        if (args.statuses == null) args.statuses = .empty;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |part| {
            const s = list_mod.trimUnicode(part);
            var ok = false;
            for (known_statuses) |ks| {
                if (std.mem.eql(u8, s, ks)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) {
                const joined = try std.mem.join(gpa, ", ", &known_statuses);
                return try std.fmt.allocPrint(gpa, "unknown status `{s}`; expected one of: {s}", .{ s, joined });
            }
            try args.statuses.?.put(gpa, s, {});
        }
    }
    return null;
}

const NodeCountErr = enum { not_integer, not_positive, too_large };

fn parseNodeCount(comptime T: type, token: []const u8) ?NodeCountErr {
    if (token.len == 0) return .not_integer;
    if (token[0] == '-') {
        const digits = token[1..];
        if (digits.len > 0) {
            var all_digits = true;
            for (digits) |b| if (!std.ascii.isDigit(b)) {
                all_digits = false;
                break;
            };
            if (all_digits) return .not_positive;
        }
        return .not_integer;
    }
    const digits = if (token[0] == '+') token[1..] else token;
    if (digits.len == 0) return .not_integer;
    for (digits) |b| if (!std.ascii.isDigit(b)) return .not_integer;
    const v = std.fmt.parseInt(T, digits, 10) catch return .too_large;
    if (v == 0) return .not_positive;
    return null;
}

fn checkNode(gpa: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    const colon1 = std.mem.indexOfScalar(u8, text, ':') orelse {
        return try std.fmt.allocPrint(gpa, "--node {s} is CORES:MEMORY_MIB or CORES:MEMORY_MIB:TARGET", .{text});
    };
    const cores = text[0..colon1];
    const rest = text[colon1 + 1 ..];
    const colon2 = std.mem.indexOfScalar(u8, rest, ':');
    const memory = if (colon2) |c| rest[0..c] else rest;
    const target: ?[]const u8 = if (colon2) |c| rest[c + 1 ..] else null;

    if (parseNodeCount(u32, cores)) |kind| {
        return switch (kind) {
            .not_positive => try std.fmt.allocPrint(gpa, "--node {s} needs positive cores and memory", .{text}),
            .too_large => try std.fmt.allocPrint(gpa, "--node {s} cores must be at most {d}", .{ text, std.math.maxInt(u32) }),
            .not_integer => try std.fmt.allocPrint(gpa, "--node {s} cores are not an integer", .{text}),
        };
    }
    if (parseNodeCount(u64, memory)) |kind| {
        return switch (kind) {
            .not_positive => try std.fmt.allocPrint(gpa, "--node {s} needs positive cores and memory", .{text}),
            .too_large => try std.fmt.allocPrint(gpa, "--node {s} memory must be at most {d} MiB", .{ text, std.math.maxInt(u64) }),
            .not_integer => try std.fmt.allocPrint(gpa, "--node {s} memory is not an integer number of MiB", .{text}),
        };
    }
    if (target) |t| {
        if (t.len == 0) return try std.fmt.allocPrint(gpa, "--node {s} has an empty target", .{text});
    }
    return null;
}

const OutcomesRes = union(enum) {
    ok: RunOutcomes,
    err: []u8,
};

fn readRecorded(gpa: Allocator, args: *const Args) !OutcomesRes {
    if (args.result) |p| return readResult(gpa, p);
    if (args.summary) |p| return readSummary(gpa, p, args.target.?);
    unreachable;
}

fn readResult(gpa: Allocator, path: []const u8) !OutcomesRes {
    const shown = try eb.displayLossy(gpa, path);
    const loaded = switch (try eb.readJsonOutput(gpa, path, "eb-pipeline run")) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const obj = switch (loaded.parsed.value) {
        .object => |o| o,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be a JSON object", .{shown}) },
    };
    const kind = if (obj.get("kind")) |kv| switch (kv) {
        .string => |s| s,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) },
    } else return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: expected kind `result`, found `{s}`", .{ shown, kind }) };
    }
    const exit_code = blk: {
        const v = obj.get("exit_code") orelse break :blk null;
        break :blk eb.jsonAsI64(v);
    } orelse return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `exit_code` must be an integer", .{shown}) };

    const lines = if (obj.get("lines")) |lv| switch (lv) {
        .array => |a| a.items,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `lines` must be an array", .{shown}) },
    } else return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `lines` must be an array", .{shown}) };

    const outcomes = switch (try collectOutcomes(gpa, lines, shown, "lines")) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };

    var deselected: std.StringHashMapUnmanaged(usize) = .empty;
    if (obj.get("deselected")) |dv| {
        const items = switch (dv) {
            .array => |a| a.items,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `deselected` must be an array", .{shown}) },
        };
        for (items, 0..) |item, i| {
            const ec = blk: {
                if (item != .object) break :blk null;
                const ev = item.object.get("easyconfig") orelse break :blk null;
                break :blk if (ev == .string) ev.string else null;
            } orelse return .{ .err = try std.fmt.allocPrint(
                gpa,
                "{s}: deselected[{d}].easyconfig must be a string",
                .{ shown, i },
            ) };
            const gop = try deselected.getOrPut(gpa, ec);
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        }
    }

    const rec_list: ?[]const u8 = if (obj.get("list")) |lv| switch (lv) {
        .string => |s| s,
        else => null,
    } else null;

    return .{ .ok = .{
        .exit_code = exit_code,
        .list_path = rec_list,
        .outcomes = outcomes,
        .deselected = deselected,
    } };
}

fn readSummary(gpa: Allocator, path: []const u8, target: []const u8) !OutcomesRes {
    const shown = try eb.displayLossy(gpa, path);
    const loaded = switch (try eb.readJsonOutput(gpa, path, "eb-pipeline status")) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const obj = switch (loaded.parsed.value) {
        .object => |o| o,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s} must be a JSON object", .{shown}) },
    };
    const kind = if (obj.get("kind")) |kv| switch (kv) {
        .string => |s| s,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) },
    } else return .{ .err = try std.fmt.allocPrint(gpa, "{s}: missing string `kind`", .{shown}) };
    if (!std.mem.eql(u8, kind, "summary")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: expected kind `summary`, found `{s}`", .{ shown, kind }) };
    }
    const targets = if (obj.get("targets")) |tv| switch (tv) {
        .array => |a| a.items,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `targets` must be an array", .{shown}) },
    } else return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `targets` must be an array", .{shown}) };

    var found: ?std.json.Value = null;
    for (targets) |t| {
        if (t == .object) {
            if (t.object.get("name")) |nv| {
                if (nv == .string and std.mem.eql(u8, nv.string, target)) {
                    found = t;
                    break;
                }
            }
        }
    }
    const entry = found orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: target `{s}` not found", .{ shown, target }) };
    };
    const t_obj = switch (entry) {
        .object => |o| o,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: target `{s}` must be an object", .{ shown, target }) },
    };
    const exit_code = blk: {
        const v = t_obj.get("exit_code") orelse break :blk null;
        break :blk eb.jsonAsI64(v);
    } orelse return .{ .err = try std.fmt.allocPrint(gpa, "{s}: target `{s}` `exit_code` must be an integer", .{ shown, target }) };

    const packages = if (t_obj.get("packages")) |pv| switch (pv) {
        .array => |a| a.items,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: target `{s}` `packages` must be an array", .{ shown, target }) },
    } else return .{ .err = try std.fmt.allocPrint(gpa, "{s}: target `{s}` `packages` must be an array", .{ shown, target }) };

    const outcomes = switch (try collectOutcomes(gpa, packages, shown, "packages")) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };

    var deselected: std.StringHashMapUnmanaged(usize) = .empty;
    if (t_obj.get("deselected")) |dv| {
        const items = switch (dv) {
            .array => |a| a.items,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: `deselected` must be an array", .{shown}) },
        };
        for (items, 0..) |item, i| {
            const ec = switch (item) {
                .string => |s| s,
                else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: deselected[{d}] must be a string", .{ shown, i }) },
            };
            const gop = try deselected.getOrPut(gpa, ec);
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        }
    }

    const rec_list: ?[]const u8 = if (t_obj.get("list")) |lv| switch (lv) {
        .string => |s| s,
        else => null,
    } else null;

    return .{ .ok = .{
        .exit_code = exit_code,
        .list_path = rec_list,
        .outcomes = outcomes,
        .deselected = deselected,
    } };
}

const CollectRes = union(enum) {
    ok: std.StringHashMapUnmanaged(OutcomeQueue),
    err: []u8,
};

fn collectOutcomes(gpa: Allocator, items: []const std.json.Value, shown_path: []const u8, field: []const u8) Allocator.Error!CollectRes {
    var map: std.StringHashMapUnmanaged(OutcomeQueue) = .empty;
    for (items, 0..) |item, i| {
        const obj = switch (item) {
            .object => |o| o,
            else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}[{d}] must be an object", .{ shown_path, field, i }) },
        };
        const ec = blk: {
            const v = obj.get("easyconfig") orelse break :blk null;
            break :blk if (v == .string) v.string else null;
        } orelse return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}[{d}].easyconfig must be a string", .{ shown_path, field, i }) };

        const status = blk: {
            const v = obj.get("status") orelse break :blk null;
            break :blk if (v == .string) v.string else null;
        } orelse return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}[{d}].status must be a string", .{ shown_path, field, i }) };

        const log_path: ?[]const u8 = if (obj.get("log")) |lv| switch (lv) {
            .string => |s| s,
            else => null,
        } else null;

        const resumed = blk: {
            for ([_][]const u8{ "note", "reason" }) |k| {
                if (obj.get(k)) |nv| {
                    if (nv == .string and std.mem.startsWith(u8, nv.string, "resumed:")) {
                        break :blk true;
                    }
                }
            }
            break :blk false;
        };

        const gop = try map.getOrPut(gpa, ec);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        try gop.value_ptr.push(gpa, .{
            .status = status,
            .log = log_path,
            .resumed = resumed,
        });
    }
    return .{ .ok = map };
}

const RetryLinesRes = union(enum) {
    ok: []RetryLine,
    err: []u8,
};

fn outcomeRetries(
    outcome: Outcome,
    explicit_statuses: ?*const std.StringHashMapUnmanaged(void),
) bool {
    if (explicit_statuses) |set| return set.contains(outcome.status);
    if (std.mem.eql(u8, outcome.status, "success")) return false;
    // A `resumed:` note may record why a line was skipped. It must not hide
    // failed, refused, pending, or unreached.
    if (outcome.resumed and std.mem.eql(u8, outcome.status, "skipped")) return false;
    return true;
}

fn takeExtraRetry(
    q: *OutcomeQueue,
    later_lines: usize,
    explicit_statuses: ?*const std.StringHashMapUnmanaged(void),
) ?Outcome {
    var i = q.head + later_lines;
    while (i < q.items.items.len) : (i += 1) {
        if (!outcomeRetries(q.items.items[i], explicit_statuses)) continue;
        return q.items.orderedRemove(i);
    }
    return null;
}

fn selectRetryLines(
    gpa: Allocator,
    lines: []const list_mod.ListLine,
    recorded: *RunOutcomes,
    explicit_statuses: ?*const std.StringHashMapUnmanaged(void),
) Allocator.Error!RetryLinesRes {
    var out: std.ArrayList(RetryLine) = .empty;
    for (lines, 0..) |line, line_idx| {
        if (recorded.outcomes.getPtr(line.easyconfig)) |q| {
            if (q.popFront()) |outcome| {
                var later_lines: usize = 0;
                for (lines[line_idx + 1 ..]) |later| {
                    if (std.mem.eql(u8, later.easyconfig, line.easyconfig)) later_lines += 1;
                }
                var keep = outcomeRetries(outcome, explicit_statuses);
                var log = outcome.log;
                if (!keep) {
                    if (takeExtraRetry(q, later_lines, explicit_statuses)) |extra| {
                        keep = true;
                        log = extra.log;
                    }
                }
                if (keep) {
                    while (takeExtraRetry(q, later_lines, explicit_statuses)) |extra| {
                        if (log == null) log = extra.log;
                    }
                    const args_const = try gpa.alloc([]const u8, line.args.len);
                    for (line.args, 0..) |a, i| args_const[i] = a;
                    try out.append(gpa, .{
                        .raw = line.raw,
                        .easyconfig = line.easyconfig,
                        .args = args_const,
                        .log = log,
                    });
                }
                continue;
            }
        }
        if (recorded.deselected.getPtr(line.easyconfig)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                continue;
            }
        }
        if (recorded.exit_code != 0) {
            const keep = if (explicit_statuses) |set| set.contains("unreached") else true;
            if (keep) {
                const args_const = try gpa.alloc([]const u8, line.args.len);
                for (line.args, 0..) |a, i| args_const[i] = a;
                try out.append(gpa, .{
                    .raw = line.raw,
                    .easyconfig = line.easyconfig,
                    .args = args_const,
                    .log = null,
                });
            }
        }
    }

    // Collect unmatched recorded outcomes in deterministic BTreeMap key order.
    var unmatched_keys: std.ArrayList([]const u8) = .empty;
    var it = recorded.outcomes.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.hasRemaining()) {
            try unmatched_keys.append(gpa, entry.key_ptr.*);
        }
    }
    std.mem.sort([]const u8, unmatched_keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    for (unmatched_keys.items) |ec| {
        for (lines) |line| {
            if (!std.mem.eql(u8, line.easyconfig, ec) and std.mem.eql(u8, basename(line.easyconfig), basename(ec))) {
                return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "recorded `easyconfig` `{s}` has no matching build-list line",
                    .{ec},
                ) };
            }
        }
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn classifyRetryLines(
    gpa: Allocator,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
    lines: []const RetryLine,
    classes: *const std.StringHashMapUnmanaged(void),
) !RetryLinesRes {
    var retryable: std.ArrayList(RetryLine) = .empty;
    for (lines) |line| {
        const log_path = line.log orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot classify `{s}`: no log was recorded", .{line.raw}) };
        };
        const job = switch (try classify.classifyLog(gpa, env_map, envp, log_path)) {
            .ok => |j| j,
            .err => |e| return .{ .err = e },
        };
        if (classes.contains(job.class) or classes.contains(job.sub_class)) {
            try retryable.append(gpa, line);
        }
    }
    return .{ .ok = try retryable.toOwnedSlice(gpa) };
}

const StringsRes = union(enum) {
    ok: [][]const u8,
    err: []u8,
};

fn filterOom(
    gpa: Allocator,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
    lines: []const RetryLine,
    node: []const u8,
    drop: bool,
    easyconfigs: []const []const u8,
    arches: []const []const u8,
    list_source: []const u8,
) !StringsRes {
    if (lines.len == 0) return .{ .ok = &.{} };

    const scratch = switch (try eb.privateTempDir(gpa, env_map, "eb-retry-list")) {
        .ok => |dir| dir,
        .err => |e| return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a directory for the easystack: {s}", .{e}) },
    };
    defer eb.removeTree(gpa, scratch);

    const es_path = try std.fs.path.join(gpa, &.{ scratch, "retry.yml" });
    if (try writeEasystack(gpa, es_path, lines)) |err_msg| return .{ .err = err_msg };

    const eb_stack_bin = env_map.get("EB_STACK_BIN") orelse "eb-stack";
    const exe = (try zc.proc.resolveExecutable(gpa, eb_stack_bin, env_map.get("PATH"))) orelse {
        const os_err = try eb.formatErrno(gpa, .NOENT);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run eb-stack stack oom: {s}", .{os_err}) };
    };

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ eb_stack_bin, "stack", "oom", "--node", node, "--easystack", es_path });
    for (easyconfigs) |dir| try argv.appendSlice(gpa, &.{ "--easyconfigs", dir });
    for (arches) |arch| try argv.appendSlice(gpa, &.{ "--arch", arch });

    const res = zc.proc.run(gpa, exe, argv.items, envp, .{
        .stdin = null,
        .stdout_limit = 16 << 20,
        .stderr_limit = 1 << 20,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "stdout exceeded limit"),
            error.TimedOut => try gpa.dupe(u8, "timed out"),
            error.Canceled => try gpa.dupe(u8, "canceled"),
            error.NotAbsolute => try gpa.dupe(u8, "executable path is not absolute"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run eb-stack stack oom: {s}", .{detail}) };
    };

    const ok_exit = switch (res.term) {
        .exited => |code| code == 0,
        .signaled => false,
    };
    if (!ok_exit) {
        const code_str = switch (res.term) {
            .exited => |c| try std.fmt.allocPrint(gpa, "{d}", .{c}),
            .signaled => |s| try std.fmt.allocPrint(gpa, "signal: {d}", .{s}),
        };
        const stderr_lossy = try eb.displayLossy(gpa, res.stderr);
        const generated = try eb.displayLossy(gpa, es_path);
        const shown_src = try eb.displayLossy(gpa, list_source);
        const source = try std.fmt.allocPrint(gpa, "generated retry easystack from {s}", .{shown_src});
        const replaced = try replaceAll(gpa, list_mod.trimUnicode(stderr_lossy), generated, source);
        if (replaced.len == 0) {
            return .{ .err = try std.fmt.allocPrint(gpa, "eb-stack stack oom exited {s}", .{code_str}) };
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "eb-stack stack oom exited {s}: {s}", .{ code_str, replaced }) };
    }

    const stdout_lossy = try eb.displayLossy(gpa, res.stdout);
    const hits = switch (try parseOomReport(gpa, stdout_lossy)) {
        .ok => |h| h,
        .err => |e| return .{ .err = e },
    };

    for (hits) |hit| {
        var matched = false;
        for (lines) |line| {
            if (hitNames(&hit, &line)) {
                matched = true;
                break;
            }
        }
        if (!matched) {
            return .{ .err = try std.fmt.allocPrint(
                gpa,
                "eb-stack stack oom warned about `{s}`, which is not a selected line",
                .{hit.file},
            ) };
        }
    }
    for (hits) |hit| {
        eb.logPrint("eb-retry-list: {s}", .{hit.line});
    }

    var kept: std.ArrayList([]const u8) = .empty;
    for (lines) |line| {
        var is_hit = false;
        if (drop) {
            for (hits) |hit| {
                if (hitNames(&hit, &line)) {
                    is_hit = true;
                    break;
                }
            }
        }
        if (!is_hit) try kept.append(gpa, line.raw);
    }
    return .{ .ok = try kept.toOwnedSlice(gpa) };
}

const OptVal = union(enum) {
    bool_true,
    string: []const u8,
    seq: std.ArrayList([]const u8),
};

const OptEntry = struct {
    key: []const u8,
    val: OptVal,
};

fn writeEasystack(gpa: Allocator, path: []const u8, lines: []const RetryLine) !?[]u8 {
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "easyconfigs:\n");

    for (lines) |line| {
        const name = basename(line.easyconfig);
        if (seen.get(name)) |prev| {
            if (!std.mem.eql(u8, prev, line.raw)) {
                return try std.fmt.allocPrint(
                    gpa,
                    "cannot check `{s}` for memory with more than one set of eb options",
                    .{name},
                );
            }
            continue;
        }
        try seen.put(gpa, name, line.raw);

        if (line.args.len == 0) {
            try out.appendSlice(gpa, "  - ");
            try easystack.writeYamlQuoted(&out, gpa, name);
            try out.append(gpa, '\n');
            continue;
        }

        // Convert eb args into YAML options mapping (matching easystack_entry).
        var opts: std.ArrayList(OptEntry) = .empty;
        var index: usize = 0;
        while (index < line.args.len) {
            const argument = line.args[index];
            var option: []const u8 = undefined;
            if (std.mem.startsWith(u8, argument, "--")) {
                option = argument[2..];
            } else if (std.mem.startsWith(u8, argument, "-")) {
                const short = argument[1..];
                const eq = std.mem.indexOfScalar(u8, short, '=');
                const kpart = if (eq) |e| short[0..e] else short;
                const cp_count = std.unicode.utf8CountCodepoints(kpart) catch kpart.len;
                if (cp_count != 1) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "cannot represent eb option `{s}` in the generated easystack",
                        .{argument},
                    );
                }
                option = short;
            } else {
                return try std.fmt.allocPrint(
                    gpa,
                    "cannot represent eb option `{s}` in the generated easystack",
                    .{argument},
                );
            }

            var key: []const u8 = undefined;
            var val: OptVal = undefined;
            var consumed: usize = 1;
            if (std.mem.indexOfScalar(u8, option, '=')) |eq| {
                key = option[0..eq];
                val = .{ .string = option[eq + 1 ..] };
                consumed = 1;
            } else if (index + 1 < line.args.len and !std.mem.startsWith(u8, line.args[index + 1], "-")) {
                key = option;
                val = .{ .string = line.args[index + 1] };
                consumed = 2;
            } else {
                key = option;
                val = .bool_true;
                consumed = 1;
            }

            if (key.len == 0) {
                return try gpa.dupe(u8, "cannot represent an empty eb option in the generated easystack");
            }

            var existing_idx: ?usize = null;
            for (opts.items, 0..) |o, oi| {
                if (std.mem.eql(u8, o.key, key)) {
                    existing_idx = oi;
                    break;
                }
            }
            if (existing_idx) |ei| {
                if (!std.mem.eql(u8, key, "amend") and !std.mem.eql(u8, key, "try-amend")) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "cannot represent repeated eb option `--{s}` in the generated easystack",
                        .{key},
                    );
                }
                const prev_entry = opts.orderedRemove(ei);
                var seq: std.ArrayList([]const u8) = .empty;
                switch (prev_entry.val) {
                    .seq => |s| seq = s,
                    .string => |s| try seq.append(gpa, s),
                    .bool_true => try seq.append(gpa, "true"),
                }
                switch (val) {
                    .string => |s| try seq.append(gpa, s),
                    .bool_true => try seq.append(gpa, "true"),
                    .seq => unreachable,
                }
                try opts.append(gpa, .{ .key = key, .val = .{ .seq = seq } });
            } else {
                try opts.append(gpa, .{ .key = key, .val = val });
            }
            index += consumed;
        }

        try out.appendSlice(gpa, "  - ");
        try easystack.writeYamlQuoted(&out, gpa, name);
        try out.appendSlice(gpa, ":\n      options:\n");
        for (opts.items) |opt| {
            try out.appendSlice(gpa, "        ");
            try easystack.writeYamlQuoted(&out, gpa, opt.key);
            switch (opt.val) {
                .bool_true => try out.appendSlice(gpa, ": true\n"),
                .string => |s| {
                    try out.appendSlice(gpa, ": ");
                    try easystack.writeYamlQuoted(&out, gpa, s);
                    try out.append(gpa, '\n');
                },
                .seq => |s| {
                    try out.appendSlice(gpa, ":\n");
                    for (s.items) |item| {
                        try out.appendSlice(gpa, "          - ");
                        try easystack.writeYamlQuoted(&out, gpa, item);
                        try out.append(gpa, '\n');
                    }
                },
            }
        }
    }

    if (try eb.writeAtomic(gpa, path, out.items)) |err_msg| {
        const shown = try eb.displayLossy(gpa, path);
        return try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ shown, err_msg });
    }
    return null;
}

const OomRes = union(enum) {
    ok: []OomHit,
    err: []u8,
};

fn parseOomReport(gpa: Allocator, stdout: []const u8) Allocator.Error!OomRes {
    var count: ?usize = null;
    var hits: std.ArrayList(OomHit) = .empty;

    var start: usize = 0;
    while (start < stdout.len) {
        const nl = std.mem.indexOfScalarPos(u8, stdout, start, '\n') orelse stdout.len;
        var line = stdout[start..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        start = if (nl < stdout.len) nl + 1 else stdout.len;

        const trimmed = list_mod.trimUnicode(line);
        // Check first whitespace-separated token for `oom=...`
        var first_tok: []const u8 = "";
        if (trimmed.len > 0) {
            var end: usize = 0;
            while (end < trimmed.len and !std.ascii.isWhitespace(trimmed[end])) : (end += 1) {}
            first_tok = trimmed[0..end];
        }
        if (std.mem.startsWith(u8, first_tok, "oom=")) {
            if (count != null) {
                return .{ .err = try gpa.dupe(u8, "eb-stack stack oom printed more than one `oom=N` line") };
            }
            const raw_num = first_tok[4..];
            const parsed = std.fmt.parseInt(usize, raw_num, 10) catch {
                return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "eb-stack stack oom printed an invalid count `oom={s}`",
                    .{raw_num},
                ) };
            };
            count = parsed;
            continue;
        }
        if (count != null) continue;

        const at = std.mem.indexOf(u8, line, oom_mark) orelse continue;
        const file = list_mod.trimUnicode(line[0..at]);
        if (file.len == 0) {
            return .{ .err = try gpa.dupe(u8, "eb-stack stack oom printed a warning with no easyconfig") };
        }
        try hits.append(gpa, .{
            .file = file,
            .required_by = try parseRequiredBy(gpa, line),
            .line = line,
        });
    }

    const oom = count orelse {
        return .{ .err = try gpa.dupe(u8, "eb-stack stack oom printed no `oom=N` line") };
    };
    if (hits.items.len != oom) {
        return .{ .err = try std.fmt.allocPrint(
            gpa,
            "eb-stack stack oom printed oom={d} but {d} warning line(s)",
            .{ oom, hits.items.len },
        ) };
    }
    return .{ .ok = try hits.toOwnedSlice(gpa) };
}

fn parseRequiredBy(gpa: Allocator, line: []const u8) Allocator.Error![][]const u8 {
    const marker = " (required by ";
    const idx = std.mem.lastIndexOf(u8, line, marker) orelse return &.{};
    var rest = line[idx + marker.len ..];
    if (std.mem.endsWith(u8, rest, ")")) rest = rest[0 .. rest.len - 1];
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, rest, ',');
    while (it.next()) |part| {
        const name = list_mod.trimUnicode(part);
        if (name.len > 0) try out.append(gpa, name);
    }
    return out.toOwnedSlice(gpa);
}

fn hitNames(hit: *const OomHit, line: *const RetryLine) bool {
    const file = basename(line.easyconfig);
    if (std.mem.eql(u8, basename(hit.file), file)) return true;
    for (hit.required_by) |rb| {
        if (std.mem.eql(u8, basename(rb), file)) return true;
    }
    return false;
}

fn basename(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfAny(u8, path, "/\\")) |idx| {
        return path[idx + 1 ..];
    }
    return path;
}

fn replaceAll(gpa: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) Allocator.Error![]u8 {
    if (needle.len == 0) return gpa.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |pos| {
        try out.appendSlice(gpa, haystack[i..pos]);
        try out.appendSlice(gpa, replacement);
        i = pos + needle.len;
    }
    try out.appendSlice(gpa, haystack[i..]);
    return out.toOwnedSlice(gpa);
}

test "checkNode validates CORES:MEMORY_MIB[:TARGET]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    try std.testing.expect((try checkNode(gpa, "32:65536")) == null);
    try std.testing.expect((try checkNode(gpa, "32:65536:x86_64/amd/zen4")) == null);
    try std.testing.expect((try checkNode(gpa, "cores:65536")) != null);
    try std.testing.expect((try checkNode(gpa, "0:65536")) != null);
    try std.testing.expect((try checkNode(gpa, "32:65536:")) != null);
    try std.testing.expect((try checkNode(gpa, "32")) != null);
}

test "parseOomReport extracts file, required_by, and verifies oom=N count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const stdout =
        \\Big.eb may run out of memory on x86_64/amd/zen4 (label): 10.0 GiB, the job has 1.0 GiB
        \\  parallel 8: 8 cores
        \\Dep.eb may run out of memory on x86_64/amd/zen4 (label): 9.0 GiB, the job has 1.0 GiB (required by Parent.eb, Other.eb)
        \\oom=2 fits=1 builds=3 nodes=1
        \\
    ;
    const hits = (try parseOomReport(gpa, stdout)).ok;
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("Big.eb", hits[0].file);
    try std.testing.expectEqual(@as(usize, 0), hits[0].required_by.len);
    try std.testing.expectEqual(@as(usize, 2), hits[1].required_by.len);
    try std.testing.expectEqualStrings("Parent.eb", hits[1].required_by[0]);
    try std.testing.expectEqualStrings("Other.eb", hits[1].required_by[1]);
}

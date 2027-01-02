//! Node agent for pulled builds (`eb-pipeline run-fill`), a hidden internal
//! command like `run-batch`.
//!
//! `run-batch` runs a fixed set of items. This agent runs whatever
//! `eb-stack stack fill` hands the node: it states the cores, the memory and
//! the time the allocation has, starts each returned task with the core count
//! the answer gives it, reports the tasks that ended on its next call, and
//! leaves when every task built or none can start.
//!
//! The spec file maps task ids to the items `run-batch` runs:
//! `{"tasks": [{"task": ID, "stem": ..., "argv": [...], "env": {...},
//! "log_path": ...}]}`. The report file has the `run-batch` shape, one entry
//! per task this node ended, and is written again after each of them.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const batch = @import("batch.zig");
const list_mod = @import("list");
const memory_limit = @import("memory_limit.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The spec file. Null builds the items from the plan's `schedule.json`:
    /// each task runs `eb` with the arguments of its line.
    spec_path: ?[]const u8,
    /// Directory of the task logs when there is no spec file.
    log_dir: []const u8 = "",
    /// The `eb` program of a spec built from `schedule.json`.
    eb_bin: []const u8 = "eb",
    report_path: []const u8,
    plan_dir: []const u8,
    worker: []const u8,
    /// Cores of the allocation. Null takes `SLURM_CPUS_ON_NODE`, and
    /// without it the cores this process may run on.
    cores: ?u32 = null,
    /// Memory of the allocation in MiB. Null takes the smallest limit that
    /// Slurm, the kernel or the machine sets.
    mem_mb: ?u64 = null,
    /// Seconds the allocation runs in all, counted from the start of the agent.
    walltime_s: ?u64 = null,
    /// Seconds after which a silent node loses its tasks.
    lease_s: u64 = 600,
    /// Seconds between calls while nothing ended.
    poll_s: u64 = 30,
    profiles: ?[]const u8 = null,
    eb_stack: []const u8 = "eb-stack",
};

/// Seconds kept free at the end of the allocation: a task expected to end
/// inside this margin is not started.
const walltime_margin_s: u64 = 60;

const SlotState = enum(u8) { idle = 0, running = 1, ended = 2 };

const Slot = struct {
    task: []const u8,
    item: batch.BatchItem,
    par: []const u8 = "1",
    env_map: zc.env.Env = undefined,
    state: std.atomic.Value(u8) = .init(@backingInt(SlotState.idle)),
    exit_code: i32 = 0,
    duration_ms: u64 = 0,
    thread: ?std.Thread = null,

    fn main(slot: *Slot) void {
        const pa = std.heap.page_allocator;
        // Two builds may share the node, so each gets its own build path and
        // the parallelism the answer gave it.
        const res = batch.runOne(pa, &slot.item, 2, slot.par, slot.env_map) catch {
            slot.exit_code = 126;
            slot.state.store(@backingInt(SlotState.ended), .seq_cst);
            return;
        };
        switch (res) {
            .ok => |rep| {
                slot.exit_code = rep.exit_code;
                slot.duration_ms = rep.duration_ms;
            },
            .err => slot.exit_code = 126,
        }
        slot.state.store(@backingInt(SlotState.ended), .seq_cst);
    }
};

const SpecResult = union(enum) { ok: []Slot, err: []u8 };

fn parseSpec(a: Allocator, text: []const u8, path: []const u8) Allocator.Error!SpecResult {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: {s}", .{ path, @errorName(e) }) };
    };
    if (val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: expected JSON object", .{path}) };
    const raw = val.object.get("tasks") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: missing tasks", .{path}) };
    if (raw != .array) return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: tasks must be array", .{path}) };
    var slots: std.ArrayList(Slot) = .empty;
    for (raw.array.items) |it_val| {
        if (it_val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: task must be object", .{path}) };
        const id_val = it_val.object.get("task") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: missing task", .{path}) };
        if (id_val != .string or id_val.string.len == 0) return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: task must be a string", .{path}) };
        for (slots.items) |s| {
            if (std.mem.eql(u8, s.task, id_val.string)) {
                return .{ .err = try std.fmt.allocPrint(a, "invalid fill spec {s}: task `{s}` is listed twice", .{ path, id_val.string }) };
            }
        }
        switch (try batch.parseItem(a, it_val, path)) {
            .ok => |item| try slots.append(a, .{ .task = id_val.string, .item = item }),
            .err => |e| return .{ .err = e },
        }
    }
    return .{ .ok = try slots.toOwnedSlice(a) };
}

/// A task id as one path segment: every byte that is not a letter, a digit,
/// `.`, `_` or `-` becomes `_`.
fn stemOf(a: Allocator, task: []const u8) Allocator.Error![]u8 {
    const out = try a.dupe(u8, task);
    for (out) |*c| {
        switch (c.*) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => c.* = '_',
        }
    }
    return out;
}

/// The items of a plan's `schedule.json`: each task runs `eb_bin` with the
/// words of its build-list line and logs to `log_dir`.
fn specFromSchedule(a: Allocator, text: []const u8, path: []const u8, log_dir: []const u8, eb_bin: []const u8) Allocator.Error!SpecResult {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: {s}", .{ path, @errorName(e) }) };
    };
    if (val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: expected JSON object", .{path}) };
    const raw = val.object.get("tasks") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: missing tasks", .{path}) };
    if (raw != .array) return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: tasks must be array", .{path}) };
    var slots: std.ArrayList(Slot) = .empty;
    for (raw.array.items) |task_val| {
        if (task_val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task must be object", .{path}) };
        const id = task_val.object.get("id") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task without id", .{path}) };
        const line = task_val.object.get("text") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task without text", .{path}) };
        if (id != .string or id.string.len == 0 or line != .string) {
            return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: id and text must be strings", .{path}) };
        }
        const stem = try stemOf(a, id.string);
        if (std.mem.eql(u8, stem, ".") or std.mem.eql(u8, stem, "..")) {
            return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task id `{s}` names no log file", .{ path, id.string }) };
        }
        for (slots.items) |s| {
            if (std.mem.eql(u8, s.item.stem, stem)) {
                return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: tasks `{s}` and `{s}` share the log name `{s}`", .{ path, s.task, id.string, stem }) };
            }
        }
        const words = switch (try list_mod.splitArgs(a, line.string)) {
            .ok => |w| w,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task `{s}`: {s}", .{ path, id.string, e }) },
        };
        if (words.len == 0) return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: task `{s}` has no arguments", .{ path, id.string }) };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, eb_bin);
        for (words) |w| try argv.append(a, w);
        try slots.append(a, .{
            .task = id.string,
            .item = .{
                .stem = stem,
                .argv = try argv.toOwnedSlice(a),
                .env = .{},
                .log_path = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "{s}.log", .{stem}) }),
            },
        });
    }
    return .{ .ok = try slots.toOwnedSlice(a) };
}

/// A task of a spec file: the task id and the item that builds it.
pub const SpecTask = struct {
    task: []const u8,
    item: batch.BatchItem,
};

/// The spec file `run-fill --spec` reads for `tasks`.
pub fn serializeSpec(a: Allocator, tasks: []const SpecTask) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"tasks\": [");
    for (tasks, 0..) |entry, ti| {
        if (ti > 0) try out.append(a, ',');
        try out.appendSlice(a, "\n    {\n      \"task\": ");
        try eb.writeJsonString(&out, a, entry.task);
        try out.appendSlice(a, ",\n      \"stem\": ");
        try eb.writeJsonString(&out, a, entry.item.stem);
        try out.appendSlice(a, ",\n      \"argv\": [");
        for (entry.item.argv, 0..) |arg, ai| {
            if (ai > 0) try out.appendSlice(a, ", ");
            try eb.writeJsonString(&out, a, arg);
        }
        try out.appendSlice(a, "],\n      \"env\": {");
        var keys: std.ArrayList([]const u8) = .empty;
        var it = entry.item.env.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (keys.items, 0..) |k, ki| {
            if (ki > 0) try out.appendSlice(a, ", ");
            try eb.writeJsonString(&out, a, k);
            try out.appendSlice(a, ": ");
            try eb.writeJsonString(&out, a, entry.item.env.get(k).?);
        }
        try out.appendSlice(a, "},\n      \"log_path\": ");
        try eb.writeJsonString(&out, a, entry.item.log_path);
        try out.appendSlice(a, "\n    }");
    }
    try out.appendSlice(a, "\n  ]\n}\n");
    return out.toOwnedSlice(a);
}

/// A task of a plan's `schedule.json`: its id and its build-list line.
pub const ScheduleTask = struct {
    id: []const u8,
    text: []const u8,
};

pub const ScheduleTasks = union(enum) { ok: []ScheduleTask, err: []u8 };

/// Read the ids and lines of `plan_dir/schedule.json`.
pub fn scheduleTasks(a: Allocator, plan_dir: []const u8) Allocator.Error!ScheduleTasks {
    const path = try std.fs.path.join(a, &.{ plan_dir, "schedule.json" });
    const raw = eb.readTextFile(a, path, 64 * 1024 * 1024) catch {
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}; `eb-stack stack shard` of 0.20.0 or later writes it", .{path}) };
    };
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: {s}", .{ path, @errorName(e) }) };
    };
    const list = if (val == .object) val.object.get("tasks") else null;
    if (list == null or list.? != .array) {
        return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: tasks must be array", .{path}) };
    }
    var out: std.ArrayList(ScheduleTask) = .empty;
    for (list.?.array.items) |task_val| {
        const id = if (task_val == .object) task_val.object.get("id") else null;
        const text = if (task_val == .object) task_val.object.get("text") else null;
        if (id == null or text == null or id.? != .string or text.? != .string) {
            return .{ .err = try std.fmt.allocPrint(a, "invalid schedule {s}: id and text must be strings", .{path}) };
        }
        try out.append(a, .{ .id = id.?.string, .text = text.?.string });
    }
    return .{ .ok = try out.toOwnedSlice(a) };
}

/// The id of the first task of `tasks` whose line is `line`.
pub fn taskOfLine(tasks: []const ScheduleTask, line: []const u8) ?[]const u8 {
    for (tasks) |t| {
        if (std.mem.eql(u8, std.mem.trim(u8, t.text, " \t\r\n"), line)) return t.id;
    }
    return null;
}

/// A worker name `stack fill` accepts, made from `raw`: at most 64 of
/// letters, digits, `.`, `_` and `-`, starting with a letter or digit.
pub fn workerName(a: Allocator, raw: []const u8) Allocator.Error![]u8 {
    const cleaned = try stemOf(a, raw);
    const starts_plain = cleaned.len > 0 and std.ascii.isAlphanumeric(cleaned[0]);
    const named = if (starts_plain) cleaned else try std.fmt.allocPrint(a, "n{s}", .{cleaned});
    return named[0..@min(named.len, 64)];
}

fn envNumber(comptime T: type, env_map: zc.env.Env, name: []const u8) ?T {
    const text = env_map.get(name) orelse return null;
    return std.fmt.parseInt(T, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

pub fn maskCores(set: linux.cpu_set_t) usize {
    var n: usize = 0;
    for (set) |word| n += @popCount(word);
    return n;
}

/// Zig 0.17.1 `CPU_COUNT` returns a 10-bit integer and panics when all 1024 affinity bits are set.
fn affinityCores() usize {
    if (@import("builtin").os.tag != .linux) return std.Thread.getCpuCount() catch 1;
    const set = std.posix.sched_getaffinity(0) catch return 1;
    return maskCores(set);
}

/// The cores the agent states.
/// `--cores` is kept.
/// Otherwise a positive `SLURM_CPUS_ON_NODE` is kept.
/// Otherwise the cores this process may run on, at least 1 and at most
/// the largest `u32`, which is the width of `--cores` on `stack fill`.
pub fn allocationCores(given: ?u32, slurm: ?u32, seen: usize) u32 {
    if (given) |n| return n;
    if (slurm) |n| {
        if (n > 0) return n;
    }
    return @intCast(@min(@max(seen, 1), std.math.maxInt(u32)));
}

/// The memory Slurm gave this node in MiB. `--mem` sets `SLURM_MEM_PER_NODE`.
/// `--mem-per-cpu` sets only `SLURM_MEM_PER_CPU`, which counts once for each
/// of the `cpus` of the allocation on this node.
pub fn slurmMem(per_node: ?u64, per_cpu: ?u64, cpus: u32) ?u64 {
    if (per_node) |m| {
        if (m > 0) return m;
    }
    const each = per_cpu orelse return null;
    return each *| cpus;
}

/// The memory in MiB that the builds of this node may use: the smallest limit
/// that Slurm, the kernel or the machine sets. `seen` is the number of cores
/// when Slurm gives none.
pub fn nodeMem(a: Allocator, env_map: zc.env.Env, seen: usize) ?u64 {
    return memory_limit.smallest(a, slurmMem(
        envNumber(u64, env_map, "SLURM_MEM_PER_NODE"),
        envNumber(u64, env_map, "SLURM_MEM_PER_CPU"),
        allocationCores(null, envNumber(u32, env_map, "SLURM_CPUS_ON_NODE"), seen),
    ));
}

/// The memory the agent states.
/// `--mem-mb` is kept, including 0.
/// Otherwise a positive limit is stated, and 0 is omitted.
pub fn allocationMem(given: ?u64, limit: ?u64) ?u64 {
    if (given) |m| return m;
    if (limit) |m| {
        if (m > 0) return m;
    }
    return null;
}

/// One task of a `stack fill` answer.
pub const Start = struct {
    task: []const u8,
    cores: u64,
};

/// The size of an allocation.
pub const Room = struct {
    cores: u64,
    mem_mb: u64,
    seconds: u64,
};

/// The allocations that would do when nothing left fits this one.
pub const Required = struct {
    /// The task that starts in an allocation of the size `least`.
    task: []const u8,
    least: Room,
    /// The size in which everything builds that waits for no failed task.
    most: Room,
};

/// What `stack fill --json` printed.
pub const Answer = struct {
    status: []const u8,
    start: []const Start,
    /// Tasks that failed on any node.
    failed: u64 = 0,
    /// Tasks left that cannot start, when the status is `stuck`.
    blocked: []const []const u8 = &.{},
    /// Null when the tasks left wait for a failed one, and when eb-stack
    /// does not state it.
    required: ?Required = null,
};

fn parseRoom(val: std.json.Value) ?Room {
    if (val != .object) return null;
    const cores = val.object.get("cores") orelse return null;
    const mem_mb = val.object.get("mem_mb") orelse return null;
    const seconds = val.object.get("seconds") orelse return null;
    return .{
        .cores = eb.jsonAsU64(cores) orelse return null,
        .mem_mb = eb.jsonAsU64(mem_mb) orelse return null,
        .seconds = eb.jsonAsU64(seconds) orelse return null,
    };
}

fn parseRequired(val: std.json.Value) ?Required {
    if (val != .object) return null;
    const least = val.object.get("least") orelse return null;
    const most = val.object.get("most") orelse return null;
    const room = parseRoom(least) orelse return null;
    const id = least.object.get("id") orelse return null;
    if (id != .string) return null;
    return .{ .task = id.string, .least = room, .most = parseRoom(most) orelse return null };
}

/// Parse the JSON line of `stack fill --json`. Null when it is not one.
pub fn parseAnswer(a: Allocator, text: []const u8) Allocator.Error!?Answer {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch return null;
    if (val != .object) return null;
    const status = val.object.get("status") orelse return null;
    if (status != .string) return null;
    var start: std.ArrayList(Start) = .empty;
    if (val.object.get("start")) |list| {
        if (list != .array) return null;
        for (list.array.items) |entry| {
            if (entry != .object) return null;
            const id = entry.object.get("id") orelse return null;
            if (id != .string) return null;
            const cores_val = entry.object.get("cores") orelse return null;
            const cores = eb.jsonAsU64(cores_val) orelse return null;
            if (cores == 0) return null;
            try start.append(a, .{ .task = id.string, .cores = cores });
        }
    }
    var blocked: std.ArrayList([]const u8) = .empty;
    if (val.object.get("blocked")) |list| {
        if (list != .array) return null;
        for (list.array.items) |id| {
            if (id != .string) return null;
            try blocked.append(a, id.string);
        }
    }
    const failed = if (val.object.get("failed")) |n| (eb.jsonAsU64(n) orelse return null) else 0;
    const required = if (val.object.get("required")) |sizes| (parseRequired(sizes) orelse return null) else null;
    return .{
        .status = status.string,
        .start = try start.toOwnedSlice(a),
        .failed = failed,
        .blocked = try blocked.toOwnedSlice(a),
        .required = required,
    };
}

/// The most task ids one message names.
const named_tasks = 5;

/// `size` in words, with the memory and the time only where the allocation
/// has a limit on them.
fn sizeText(a: Allocator, size: Room, mem_limit: bool, time_limit: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{d} core(s)", .{size.cores});
    if (mem_limit) try out.print(a, ", {d} MB", .{size.mem_mb});
    if (time_limit) try out.print(a, ", {d} s", .{size.seconds});
    return out.toOwnedSlice(a);
}

/// Why the agent stops with a `stuck` answer. When something is left that
/// waits for no failed task, the allocation is too small for it, and the
/// message states its size and, when the answer has it, the size that would
/// do. `left_s` is the time the agent offered.
fn stuckReason(a: Allocator, answer: *const Answer, cores: u32, mem_mb: ?u64, left_s: ?u64) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (answer.blocked.len == 0) {
        try out.print(a, "no task is left, {d} failed", .{answer.failed});
        return out.toOwnedSlice(a);
    }
    try out.appendSlice(a, "no task left can start");
    if (answer.failed == 0 or answer.required != null) {
        try out.print(a, " in this allocation ({d} core(s)", .{cores});
        if (mem_mb) |m| try out.print(a, ", {d} MB", .{m});
        if (left_s) |s| try out.print(a, ", {d} s left", .{s});
        try out.append(a, ')');
    }
    if (answer.failed > 0) try out.print(a, ", {d} failed", .{answer.failed});
    const shown = @min(answer.blocked.len, named_tasks);
    for (answer.blocked[0..shown], 0..) |id, i| {
        try out.print(a, "{s}{s}", .{ if (i == 0) ": " else ", ", id });
    }
    if (answer.blocked.len > shown) try out.print(a, " and {d} more", .{answer.blocked.len - shown});
    const required = answer.required orelse return out.toOwnedSlice(a);
    const least = try sizeText(a, required.least, mem_mb != null, left_s != null);
    const most = try sizeText(a, required.most, mem_mb != null, left_s != null);
    try out.print(a, ". Enough for {s}: {s}", .{ required.task, least });
    if (!std.mem.eql(u8, least, most)) try out.print(a, ". Enough for all that can build: {s}", .{most});
    return out.toOwnedSlice(a);
}

fn sleepMillis(ms: u64) void {
    const ts: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    _ = linux.nanosleep(&ts, null);
}

const CallResult = union(enum) {
    ok: struct { code: i32, stdout: []const u8 },
    err: []u8,
};

fn openTrunc(a: Allocator, path: []const u8) !union(enum) { ok: zc.sys.fd_t, err: []u8 } {
    const fd = zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ path, try eb.formatOsError(a, err) }) };
    };
    return .{ .ok = fd };
}

/// Run `eb-stack stack fill` with `argv`. Its standard output goes to
/// `out_path` and is read back; its standard error goes to `err_path`.
fn callFill(a: Allocator, argv: []const []const u8, out_path: []const u8, err_path: []const u8, env_map: zc.env.Env) !CallResult {
    const out_fd = switch (try openTrunc(a, out_path)) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(out_fd);
    const err_fd = switch (try openTrunc(a, err_path)) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(err_fd);

    var env_b = try zc.env.Builder.fromEnv(a, env_map);
    defer env_b.deinit();
    const envp = try env_b.envp();
    const resolved = (zc.proc.resolveExecutable(a, argv[0], env_b.get("PATH")) catch {
        return .{ .err = try std.fmt.allocPrint(a, "cannot run {s}", .{argv[0]}) };
    }) orelse {
        return .{ .err = try std.fmt.allocPrint(a, "{s} is not on PATH", .{argv[0]}) };
    };
    const res = zc.proc.run(a, resolved, argv, envp, .{
        .stdout_fd = out_fd,
        .stderr_fd = err_fd,
        .timeout_ms = null,
        .new_session = false,
        .cancel = null,
        .exec_error = true,
    }) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot run {s}: {s}", .{ argv[0], @errorName(e) }) };
    };
    defer res.deinit(a);
    const code: i32 = @intCast(res.term.code());
    const text = eb.readTextFile(a, out_path, 64 * 1024 * 1024) catch {
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}", .{out_path}) };
    };
    return .{ .ok = .{ .code = code, .stdout = text } };
}

fn findSlot(slots: []Slot, task: []const u8) ?*Slot {
    for (slots) |*slot| {
        if (std.mem.eql(u8, slot.task, task)) return slot;
    }
    return null;
}

fn runningCount(slots: []Slot) usize {
    var n: usize = 0;
    for (slots) |*slot| {
        if (slot.state.load(.seq_cst) == @backingInt(SlotState.running)) n += 1;
    }
    return n;
}

fn anyEnded(slots: []Slot) bool {
    for (slots) |*slot| {
        if (slot.state.load(.seq_cst) == @backingInt(SlotState.ended)) return true;
    }
    return false;
}

/// The lock that `stack fill` has to take on a plan in this kind of file
/// system. On GPFS every node sees a record lock, and the default flock of
/// older eb-stack releases can stay on its own node.
fn planLock(kind: zc.fsprofile.FsKind) []const []const u8 {
    return if (kind == .gpfs) &.{ "--lock-kind", "posix" } else &.{};
}

fn fileSystem(a: Allocator, dir: []const u8) zc.fsprofile.FsKind {
    const fd = zc.sys.openat(zc.fsx.cwd, dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return .unknown;
    defer zc.sys.close(fd);
    const profile = zc.fsprofile.probeFd(a, fd) catch return .unknown;
    return profile.kind;
}

pub fn execute(a: Allocator, opts: Options, env_map: zc.env.Env) !batch.ExecResult {
    const source = opts.spec_path orelse try std.fs.path.join(a, &.{ opts.plan_dir, "schedule.json" });
    const raw = eb.readTextFile(a, source, 64 * 1024 * 1024) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else if (err == error.NotRegularFile) "not a regular file" else @errorName(err);
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ source, detail }),
        } };
    };
    const parsed = if (opts.spec_path != null)
        try parseSpec(a, raw, source)
    else
        try specFromSchedule(a, raw, source, opts.log_dir, opts.eb_bin);
    const slots = switch (parsed) {
        .ok => |s| s,
        .err => |e| return .{ .err = .{ .code = eb.Exit.failed, .msg = e } },
    };
    for (slots) |*slot| slot.env_map = env_map;

    const seen = affinityCores();
    const cores: u32 = allocationCores(opts.cores, envNumber(u32, env_map, "SLURM_CPUS_ON_NODE"), seen);
    const mem_mb: ?u64 = allocationMem(opts.mem_mb, nodeMem(a, env_map, seen));
    const plan_lock = planLock(fileSystem(a, opts.plan_dir));

    batch.installSignalHandlers();

    const out_path = try std.fmt.allocPrint(a, "{s}.fill.out", .{opts.report_path});
    const err_path = try std.fmt.allocPrint(a, "{s}.fill.err", .{opts.report_path});
    const started_ns = eb.monoNanos();

    var reports: std.ArrayList(batch.BatchItemReport) = .empty;
    // Tasks the answer named and the spec does not hold are reported failed.
    var unknown: std.ArrayList([]const u8) = .empty;
    var fatal: ?[]u8 = null;
    var reason: ?[]const u8 = null;
    var left_s: ?u64 = null;
    var out_of_time = false;

    while (batch.interruptedSig() == null) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ opts.eb_stack, "stack", "fill", "--json", "--plan-dir", opts.plan_dir, "--worker", opts.worker });
        try argv.appendSlice(a, &.{ "--cores", try std.fmt.allocPrint(a, "{d}", .{cores}) });
        try argv.appendSlice(a, &.{ "--lease", try std.fmt.allocPrint(a, "{d}", .{opts.lease_s}) });
        if (mem_mb) |m| try argv.appendSlice(a, &.{ "--mem-mb", try std.fmt.allocPrint(a, "{d}", .{m}) });
        if (opts.profiles) |p| try argv.appendSlice(a, &.{ "--profiles", p });
        try argv.appendSlice(a, plan_lock);
        if (opts.walltime_s) |total| {
            const used: u64 = @intCast((eb.monoNanos() -| started_ns) / 1_000_000_000);
            const left = (total -| used) -| walltime_margin_s;
            out_of_time = left == 0;
            left_s = left;
            try argv.appendSlice(a, &.{ "--seconds-left", try std.fmt.allocPrint(a, "{d}", .{left}) });
        }
        var reported: std.ArrayList(*Slot) = .empty;
        for (slots) |*slot| {
            if (slot.state.load(.seq_cst) != @backingInt(SlotState.ended)) continue;
            if (slot.thread) |handle| handle.join();
            slot.thread = null;
            if (slot.exit_code == 0) {
                try argv.appendSlice(a, &.{ "--done", try std.fmt.allocPrint(a, "{s}={d}", .{ slot.task, slot.duration_ms / 1000 }) });
            } else {
                try argv.appendSlice(a, &.{ "--failed", slot.task });
            }
            try reported.append(a, slot);
        }
        for (unknown.items) |task| try argv.appendSlice(a, &.{ "--failed", task });

        const call = switch (try callFill(a, argv.items, out_path, err_path, env_map)) {
            .ok => |c| c,
            .err => |msg| {
                fatal = msg;
                break;
            },
        };
        if (call.code != 0 and call.code != 75 and call.code != 76 and call.code != 77) {
            fatal = try std.fmt.allocPrint(a, "{s} stack fill exited {d}; its messages are in {s}", .{ opts.eb_stack, call.code, err_path });
            break;
        }
        const answer = (try parseAnswer(a, call.stdout)) orelse {
            fatal = try std.fmt.allocPrint(a, "{s} stack fill printed no answer; see {s}", .{ opts.eb_stack, out_path });
            break;
        };
        unknown.clearRetainingCapacity();
        for (reported.items) |slot| {
            try reports.append(a, .{ .stem = slot.item.stem, .exit_code = slot.exit_code, .duration_ms = slot.duration_ms });
            slot.state.store(@backingInt(SlotState.idle), .seq_cst);
        }
        if (reported.items.len > 0) {
            const json = try batch.serializeReport(a, reports.items, null);
            if (try eb.writeAtomic(a, opts.report_path, json)) |err_msg| {
                fatal = try std.fmt.allocPrint(a, "cannot write fill report {s}: {s}", .{ opts.report_path, err_msg });
                break;
            }
        }

        for (answer.start) |start| {
            const slot = findSlot(slots, start.task) orelse {
                try unknown.append(a, start.task);
                continue;
            };
            if (slot.state.load(.seq_cst) != @backingInt(SlotState.idle)) continue;
            slot.par = try std.fmt.allocPrint(a, "{d}", .{start.cores});
            slot.exit_code = 0;
            slot.duration_ms = 0;
            slot.state.store(@backingInt(SlotState.running), .seq_cst);
            slot.thread = std.Thread.spawn(.{}, Slot.main, .{slot}) catch null;
            if (slot.thread == null) {
                slot.exit_code = 126;
                slot.state.store(@backingInt(SlotState.ended), .seq_cst);
            }
        }
        if (unknown.items.len > 0 or anyEnded(slots)) continue;

        const running = runningCount(slots);
        if (running == 0) {
            if (std.mem.eql(u8, answer.status, "complete")) break;
            if (std.mem.eql(u8, answer.status, "stuck")) {
                const why = try stuckReason(a, &answer, cores, mem_mb, left_s);
                eb.logPrint("ERROR [fill] {s}: {s}", .{ opts.worker, why });
                reason = why;
                break;
            }
            // The allocation has no time for another task. What is left
            // belongs to the other nodes.
            if (out_of_time) break;
        }
        // Ask again when a build ends, and at least once in a third of the
        // lease so the node keeps its tasks.
        const renew_s = @max(@min(opts.poll_s, opts.lease_s / 3), 1);
        var waited_ms: u64 = 0;
        while (waited_ms < renew_s * 1000 and batch.interruptedSig() == null and !anyEnded(slots)) : (waited_ms += 200) {
            sleepMillis(200);
        }
    }

    // A signal cancels the builds through the shared flag; wait for them.
    for (slots) |*slot| {
        if (slot.thread) |handle| handle.join();
        slot.thread = null;
    }
    if (batch.interruptedSig()) |sig| {
        // The builds were cut short, so they are not reported. Their lease
        // ends and another node takes them.
        return .{ .ok = @intCast(@min(128 + sig, 255)) };
    }
    if (fatal) |msg| return .{ .err = .{ .code = eb.Exit.failed, .msg = msg } };

    const json = try batch.serializeReport(a, reports.items, reason);
    if (try eb.writeAtomic(a, opts.report_path, json)) |err_msg| {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot write fill report {s}: {s}", .{ opts.report_path, err_msg }),
        } };
    }
    for (reports.items) |r| {
        if (r.exit_code != 0) return .{ .ok = @intCast(@min(@max(r.exit_code, 0), 255)) };
    }
    if (reason != null) return .{ .ok = eb.Exit.failed };
    return .{ .ok = 0 };
}

test "a fill answer names the tasks to start and their cores" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const answer = (try parseAnswer(a,
        \\{"status":"start","start":[{"id":"L3","cores":8,"mem_mb":10240,"seconds":90,"text":"a.eb"},{"id":"M:zlib/1.3.1","cores":2,"mem_mb":4096,"seconds":10,"text":"zlib-1.3.1.eb"}],"done":0,"failed":0,"running":2,"tasks":5}
    )).?;
    try std.testing.expectEqualStrings("start", answer.status);
    try std.testing.expectEqual(@as(usize, 2), answer.start.len);
    try std.testing.expectEqualStrings("L3", answer.start[0].task);
    try std.testing.expectEqual(@as(u64, 8), answer.start[0].cores);
    try std.testing.expectEqualStrings("M:zlib/1.3.1", answer.start[1].task);
}

test "a fill answer without tasks keeps its status" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const answer = (try parseAnswer(a, "{\"status\":\"wait\",\"done\":1,\"failed\":0,\"running\":1,\"tasks\":5}\n")).?;
    try std.testing.expectEqualStrings("wait", answer.status);
    try std.testing.expectEqual(@as(usize, 0), answer.start.len);
    try std.testing.expect((try parseAnswer(a, "not json")) == null);
    try std.testing.expect((try parseAnswer(a, "{\"status\":\"start\",\"start\":[{\"id\":\"L1\",\"cores\":0}]}")) == null);
}

test "a fill spec maps task ids to items and refuses a repeated id" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try parseSpec(a,
        \\{"tasks":[{"task":"L1","stem":"a-1.0","argv":["eb","a-1.0.eb"],"log_path":"logs/a.log"}]}
    , "spec.json");
    try std.testing.expect(good == .ok);
    try std.testing.expectEqualStrings("L1", good.ok[0].task);
    try std.testing.expectEqualStrings("a-1.0", good.ok[0].item.stem);
    const twice = try parseSpec(a,
        \\{"tasks":[{"task":"L1","stem":"a","argv":["eb"],"log_path":"a.log"},{"task":"L1","stem":"b","argv":["eb"],"log_path":"b.log"}]}
    , "spec.json");
    try std.testing.expect(twice == .err);
}

test "a schedule gives each task an eb call and a log named for its id" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try specFromSchedule(a,
        \\{"tasks":[{"id":"M:zlib/1.3.1","text":"zlib-1.3.1.eb"},{"id":"L2","text":"a-1.0.eb --robot --from-commit=abc"}]}
    , "schedule.json", "logs", "eb");
    try std.testing.expect(got == .ok);
    try std.testing.expectEqualStrings("M_zlib_1.3.1", got.ok[0].item.stem);
    try std.testing.expectEqualStrings("logs/M_zlib_1.3.1.log", got.ok[0].item.log_path);
    try std.testing.expectEqual(@as(usize, 4), got.ok[1].item.argv.len);
    try std.testing.expectEqualStrings("eb", got.ok[1].item.argv[0]);
    try std.testing.expectEqualStrings("--from-commit=abc", got.ok[1].item.argv[3]);
    const clash = try specFromSchedule(a,
        \\{"tasks":[{"id":"M:a/1","text":"a.eb"},{"id":"M_a_1","text":"b.eb"}]}
    , "schedule.json", "logs", "eb");
    try std.testing.expect(clash == .err);
}

test "a full affinity mask counts every bit" {
    if (@import("builtin").os.tag != .linux) return;
    const t = std.testing;
    const full: linux.cpu_set_t = @splat(std.math.maxInt(usize));
    try t.expectEqual(@as(usize, 1024), linux.CPU_SETSIZE * 8);
    try t.expectEqual(@as(usize, 1024), maskCores(full));
    var almost = full;
    almost[0] = std.math.maxInt(usize) - 1;
    try t.expectEqual(@as(usize, 1023), maskCores(almost));
}

test "a worker name is made plain and short" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("run_7-cpu", try workerName(a, "run/7-cpu"));
    try std.testing.expectEqualStrings("n_x", try workerName(a, "/x"));
    try std.testing.expectEqualStrings("pr-1234.rome_gpu", try workerName(a, "pr-1234.rome+gpu"));
    try std.testing.expectEqualStrings("pr-1234.rome_gpu", try workerName(a, "pr-1234.rome:gpu"));
    try std.testing.expectEqualStrings("pr-1234.rome_gpu", try workerName(a, "pr-1234.rome@gpu"));
    try std.testing.expectEqualStrings("pr-1234.rome_gpu", try workerName(a, "pr-1234.rome_gpu"));
    const cut_src: [65]u8 = @splat('b');
    try std.testing.expectEqualStrings(cut_src[0..64], try workerName(a, &cut_src));
    const long: [80]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 64), (try workerName(a, &long)).len);
}

test "a written spec reads back with its task ids" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = [_][]const u8{ "eb", "a-1.0.eb" };
    const tasks = [_]SpecTask{.{
        .task = "M:a/1.0",
        .item = .{ .stem = "a-1.0", .argv = &argv, .env = .{}, .log_path = "logs/a.log" },
    }};
    const text = try serializeSpec(a, &tasks);
    const back = try parseSpec(a, text, "spec.json");
    try std.testing.expect(back == .ok);
    try std.testing.expectEqualStrings("M:a/1.0", back.ok[0].task);
    try std.testing.expectEqualStrings("a-1.0.eb", back.ok[0].item.argv[1]);
}

test "the agent takes its cores and memory from the allocation when they are absent" {
    try std.testing.expectEqual(@as(u32, 6), allocationCores(6, 12, 4));
    try std.testing.expectEqual(@as(u32, 12), allocationCores(null, 12, 4));
    try std.testing.expectEqual(@as(u32, 4), allocationCores(null, 0, 4));
    try std.testing.expectEqual(@as(u32, 4), allocationCores(null, null, 4));
    try std.testing.expectEqual(@as(u32, 1), allocationCores(null, null, 0));
    try std.testing.expectEqual(@as(u32, 1), allocationCores(null, 0, 0));
    try std.testing.expectEqual(std.math.maxInt(u32), allocationCores(null, null, @as(usize, std.math.maxInt(u32)) + 1));
    try std.testing.expectEqual(std.math.maxInt(u32), allocationCores(null, 0, @as(usize, std.math.maxInt(u32)) + 8));
    try std.testing.expectEqual(@as(u32, 0), allocationCores(0, 12, 4));
    try std.testing.expectEqual(@as(?u64, 900), allocationMem(900, 2048));
    try std.testing.expectEqual(@as(?u64, 2048), allocationMem(null, 2048));
    try std.testing.expectEqual(@as(?u64, null), allocationMem(null, 0));
    try std.testing.expectEqual(@as(?u64, null), allocationMem(null, null));
    try std.testing.expectEqual(@as(?u64, 0), allocationMem(0, 2048));
}

test "memory given per CPU counts for each CPU of the node" {
    try std.testing.expectEqual(@as(?u64, 1024), slurmMem(null, 512, 2));
    try std.testing.expectEqual(@as(?u64, 1024), slurmMem(0, 512, 2));
    try std.testing.expectEqual(@as(?u64, 4096), slurmMem(4096, 512, 2));
    try std.testing.expectEqual(@as(?u64, 0), slurmMem(null, 0, 2));
    try std.testing.expectEqual(@as(?u64, null), slurmMem(null, null, 2));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), slurmMem(null, std.math.maxInt(u64), 2));
}

test "a plan on GPFS gets the lock that every node sees" {
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "--lock-kind", "posix" }), planLock(.gpfs));
    try std.testing.expectEqual(@as(usize, 0), planLock(.nfs).len);
    try std.testing.expectEqual(@as(usize, 0), planLock(.unknown).len);
}

test "a stuck answer says what holds the tasks back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small = (try parseAnswer(a, "{\"status\":\"stuck\",\"blocked\":[\"L1\",\"L2\"],\"failed\":0}")).?;
    try std.testing.expectEqualStrings(
        "no task left can start in this allocation (2 core(s), 1024 MB, 90 s left): L1, L2",
        try stuckReason(a, &small, 2, 1024, 90),
    );
    try std.testing.expectEqualStrings(
        "no task left can start in this allocation (2 core(s)): L1, L2",
        try stuckReason(a, &small, 2, null, null),
    );
    const failed = (try parseAnswer(a, "{\"status\":\"stuck\",\"blocked\":[\"L3\"],\"failed\":1}")).?;
    try std.testing.expectEqualStrings("no task left can start, 1 failed: L3", try stuckReason(a, &failed, 2, 1024, null));
    try std.testing.expect((try parseAnswer(a, "{\"status\":\"stuck\",\"blocked\":[1]}")) == null);
}

test "a stuck answer says which allocation would do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sizes =
        \\"required":{"least":{"id":"L1","cores":1,"mem_mb":3072,"seconds":10},"most":{"cores":1,"mem_mb":61440,"seconds":900}}}
    ;
    const small = (try parseAnswer(a, "{\"status\":\"stuck\",\"blocked\":[\"L1\",\"L2\"],\"failed\":0," ++ sizes)).?;
    try std.testing.expectEqualStrings(
        "no task left can start in this allocation (2 core(s), 1024 MB, 90 s left): L1, L2. Enough for L1: 1 core(s), 3072 MB, 10 s. Enough for all that can build: 1 core(s), 61440 MB, 900 s",
        try stuckReason(a, &small, 2, 1024, 90),
    );
    // Without a limit on memory and time the two sizes are the same.
    try std.testing.expectEqualStrings(
        "no task left can start in this allocation (2 core(s)): L1, L2. Enough for L1: 1 core(s)",
        try stuckReason(a, &small, 2, null, null),
    );
    const failed = (try parseAnswer(a, "{\"status\":\"stuck\",\"blocked\":[\"L1\",\"L3\"],\"failed\":1," ++ sizes)).?;
    try std.testing.expectEqualStrings(
        "no task left can start in this allocation (2 core(s), 1024 MB), 1 failed: L1, L3. Enough for L1: 1 core(s), 3072 MB. Enough for all that can build: 1 core(s), 61440 MB",
        try stuckReason(a, &failed, 2, 1024, null),
    );
    try std.testing.expect((try parseAnswer(a, "{\"status\":\"stuck\",\"required\":{\"least\":{\"id\":\"L1\"}}}")) == null);
}

test "a schedule line names its task" {
    const tasks = [_]ScheduleTask{
        .{ .id = "L1", .text = "A-1.0.eb" },
        .{ .id = "M:zlib/1.3.1", .text = "zlib-1.3.1.eb\n" },
    };
    try std.testing.expectEqualStrings("L1", taskOfLine(&tasks, "A-1.0.eb").?);
    try std.testing.expectEqualStrings("M:zlib/1.3.1", taskOfLine(&tasks, "zlib-1.3.1.eb").?);
    try std.testing.expect(taskOfLine(&tasks, "B-2.0.eb") == null);
}

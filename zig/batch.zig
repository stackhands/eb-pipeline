//! Typed in-allocation batch runner for grouped prelude and `cpu-prerequisites`
//! waves (`eb-pipeline run-batch --spec FILE --report FILE`, parity port of
//! `src/batch.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const BatchItem = struct {
    stem: []const u8,
    argv: []const []const u8,
    env: std.StringArrayHashMapUnmanaged([]const u8),
    log_path: []const u8,
};

pub const BatchSpec = struct {
    concurrency: u32,
    waves: []const []const BatchItem,
};

pub const BatchItemReport = struct {
    stem: []const u8,
    exit_code: i32,
    duration_ms: u64,
};

pub const BatchReport = struct {
    items: []const BatchItemReport,
    /// Why the node agent stopped with tasks left.
    reason: ?[]const u8 = null,
};

pub const ExecResult = union(enum) {
    ok: u8,
    err: struct { code: u8, msg: []u8 },
};

var g_batch_sig: std.atomic.Value(i32) = .init(0);
pub var g_batch_cancel: std.atomic.Value(bool) = .init(false);

fn onSignal(sig: linux.SIG) callconv(.c) void {
    g_batch_sig.store(@intCast(@backingInt(sig)), .seq_cst);
    g_batch_cancel.store(true, .seq_cst);
}

pub fn installSignalHandlers() void {
    g_batch_sig.store(0, .seq_cst);
    g_batch_cancel.store(false, .seq_cst);
    const sigs = [_]linux.SIG{ .INT, .TERM };
    for (sigs) |sig| {
        const sa: linux.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        _ = linux.sigaction(sig, &sa, null);
    }
}

pub fn interruptedSig() ?i32 {
    const s = g_batch_sig.load(.seq_cst);
    return if (s != 0) s else null;
}

fn scaledParallel(a: Allocator, concurrency: usize, env_map: zc.env.Env) Allocator.Error!?[]u8 {
    if (concurrency <= 1) return null;
    const base: usize = blk: {
        if (env_map.get("EASYBUILD_PARALLEL")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (std.fmt.parseInt(usize, trimmed, 10)) |n| {
                if (n > 0) break :blk n;
            } else |_| {}
        }
        break :blk std.Thread.getCpuCount() catch return null;
    };
    const scaled = @max(base / concurrency, 1);
    return try std.fmt.allocPrint(a, "{d}", .{scaled});
}

fn isInternalHelper(sub: []const u8) bool {
    return std.mem.eql(u8, sub, "__job-dir") or
        std.mem.eql(u8, sub, "__module-exec") or
        std.mem.eql(u8, sub, "__worker-status") or
        std.mem.eql(u8, sub, "__rebuild-dispatch") or
        std.mem.eql(u8, sub, "__env0") or
        std.mem.eql(u8, sub, "__inventory-emit") or
        std.mem.eql(u8, sub, "__elf-check") or
        std.mem.eql(u8, sub, "run-batch") or
        std.mem.eql(u8, sub, "run-fill");
}

fn substSelfArgv(a: Allocator, argv: []const []const u8) Allocator.Error![]const []const u8 {
    var needs = false;
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "eb-pipeline") and (i == 0 or (i + 1 < argv.len and isInternalHelper(argv[i + 1])))) {
            needs = true;
            break;
        }
    }
    if (!needs) return argv;
    const self_path = (try eb.selfExePath(a)) orelse return argv;
    var out = try a.alloc([]const u8, argv.len);
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "eb-pipeline") and (i == 0 or (i + 1 < argv.len and isInternalHelper(argv[i + 1])))) {
            out[i] = self_path;
        } else {
            out[i] = arg;
        }
    }
    return out;
}

fn validBatchStem(stem: []const u8) bool {
    if (stem.len == 0) return false;
    if (std.mem.eql(u8, stem, ".") or std.mem.eql(u8, stem, "..")) return false;
    for (stem) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return false,
        }
    }
    return true;
}

pub const RunOneResult = union(enum) { ok: BatchItemReport, err: []u8 };

pub fn runOne(
    gpa: Allocator,
    item: *const BatchItem,
    concurrency: usize,
    scaled_par: ?[]const u8,
    env_map: zc.env.Env,
) !RunOneResult {
    if (item.argv.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "batch item `{s}` has empty argv", .{item.stem}) };
    }
    if (std.fs.path.dirname(item.log_path)) |dir| {
        if (dir.len > 0) {
            native_exec.mkdirAllNative(gpa, dir) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(gpa, se) else @errorName(err);
                return .{ .err = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ dir, detail }) };
            };
        }
    }

    const log_fd = zc.sys.openat(zc.fsx.cwd, item.log_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ item.log_path, try eb.formatOsError(gpa, err) }) };
    };
    defer zc.sys.close(log_fd);

    var env_b = try zc.env.Builder.fromEnv(gpa, env_map);
    defer env_b.deinit();

    if (concurrency > 1) {
        if (scaled_par) |par| {
            if (!item.env.contains("EASYBUILD_PARALLEL")) {
                try env_b.set("EASYBUILD_PARALLEL", par);
            }
        }
        if (!item.env.contains("EASYBUILD_BUILDPATH")) {
            if (env_map.get("EASYBUILD_BUILDPATH")) |bp| {
                if (bp.len > 0) {
                    if (!validBatchStem(item.stem)) {
                        return .{ .err = try std.fmt.allocPrint(gpa, "batch item stem `{s}` is not a single safe path segment", .{item.stem}) };
                    }
                    const isolated = try std.fs.path.join(gpa, &.{ bp, item.stem });
                    defer gpa.free(isolated);
                    native_exec.mkdirAllNative(gpa, isolated) catch |err| {
                        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(gpa, se) else @errorName(err);
                        return .{ .err = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ isolated, detail }) };
                    };
                    const dir_fd = zc.sys.openat(zc.fsx.cwd, isolated, .{
                        .ACCMODE = .RDONLY,
                        .DIRECTORY = true,
                        .NOFOLLOW = true,
                        .CLOEXEC = true,
                    }, 0) catch |err| {
                        return .{ .err = try std.fmt.allocPrint(gpa, "cannot open {s}: {s}", .{ isolated, try eb.formatOsError(gpa, err) }) };
                    };
                    defer zc.sys.close(dir_fd);
                    try env_b.set("EASYBUILD_BUILDPATH", isolated);
                }
            }
        }
    }
    var it = item.env.iterator();
    while (it.next()) |ent| {
        try env_b.set(ent.key_ptr.*, ent.value_ptr.*);
    }

    const child_envp = try env_b.envp();
    const eff_argv = try substSelfArgv(gpa, item.argv);
    defer if (eff_argv.ptr != item.argv.ptr) gpa.free(eff_argv);

    const started = eb.monoNanos();
    const resolved = (zc.proc.resolveExecutable(gpa, eff_argv[0], env_b.get("PATH")) catch {
        const dur_ms: u64 = @intCast((eb.monoNanos() -| started) / 1_000_000);
        return .{ .ok = .{ .stem = item.stem, .exit_code = 126, .duration_ms = dur_ms } };
    }) orelse {
        const dur_ms: u64 = @intCast((eb.monoNanos() -| started) / 1_000_000);
        return .{ .ok = .{ .stem = item.stem, .exit_code = 127, .duration_ms = dur_ms } };
    };
    defer gpa.free(resolved);

    const res = zc.proc.run(gpa, resolved, eff_argv, child_envp, .{
        .stdout_fd = log_fd,
        .stderr_fd = log_fd,
        .timeout_ms = null,
        .new_session = true,
        .cancel = &g_batch_cancel,
        .exec_error = true,
    }) catch |e| {
        const dur_ms: u64 = @intCast((eb.monoNanos() -| started) / 1_000_000);
        if (e == error.Canceled) {
            const sig = interruptedSig() orelse 15;
            return .{ .ok = .{ .stem = item.stem, .exit_code = 128 + sig, .duration_ms = dur_ms } };
        }
        const code: i32 = if (e == error.NotFound) 127 else 126;
        return .{ .ok = .{ .stem = item.stem, .exit_code = code, .duration_ms = dur_ms } };
    };
    defer res.deinit(gpa);

    const dur_ms: u64 = @intCast((eb.monoNanos() -| started) / 1_000_000);
    return .{ .ok = .{
        .stem = item.stem,
        .exit_code = @intCast(res.term.code()),
        .duration_ms = dur_ms,
    } };
}

pub const ItemResult = union(enum) { ok: BatchItem, err: []u8 };

/// One item of a spec file: `stem`, `argv`, `log_path` and an optional `env`
/// object. `path` names the spec in a refusal.
pub fn parseItem(a: Allocator, it_val: std.json.Value, path: []const u8) Allocator.Error!ItemResult {
    if (it_val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: item must be object", .{path}) };
    const io = it_val.object;
    const stem = if (io.get("stem")) |s| (if (s == .string) s.string else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing stem", .{path}) }) else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing stem", .{path}) };
    if (!validBatchStem(stem)) {
        return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: stem `{s}` is not a single safe path segment", .{ path, stem }) };
    }
    const log_path = if (io.get("log_path")) |s| (if (s == .string) s.string else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing log_path", .{path}) }) else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing log_path", .{path}) };
    const raw_argv = if (io.get("argv")) |av| (if (av == .array) av.array.items else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing argv", .{path}) }) else return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing argv", .{path}) };

    var argv: std.ArrayList([]const u8) = .empty;
    var env_map: std.StringArrayHashMapUnmanaged([]const u8) = .{};
    var committed = false;
    defer if (!committed) {
        argv.deinit(a);
        env_map.deinit(a);
    };
    for (raw_argv) |arg| {
        if (arg != .string) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: argv entry must be string", .{path}) };
        try argv.append(a, arg.string);
    }

    if (io.get("env")) |ev| {
        if (ev != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: env must be object", .{path}) };
        var eit = ev.object.iterator();
        while (eit.next()) |ent| {
            if (ent.value_ptr.* != .string) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: env value must be string", .{path}) };
            try env_map.put(a, ent.key_ptr.*, ent.value_ptr.*.string);
        }
    }

    const argv_owned = try argv.toOwnedSlice(a);
    committed = true;
    return .{ .ok = .{
        .stem = stem,
        .argv = argv_owned,
        .env = env_map,
        .log_path = log_path,
    } };
}

fn parseSpec(a: Allocator, text: []const u8, path: []const u8) !union(enum) { ok: BatchSpec, err: []u8 } {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: {s}", .{ path, @errorName(e) }) };
    };
    if (val != .object) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: expected JSON object", .{path}) };
    const obj = val.object;

    const conc_u64 = blk: {
        const raw = obj.get("concurrency") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing concurrency", .{path}) };
        break :blk eb.jsonAsU64(raw) orelse return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: invalid concurrency", .{path}) };
    };

    const raw_waves = blk: {
        const w = obj.get("waves") orelse return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: missing waves", .{path}) };
        if (w != .array) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: waves must be array", .{path}) };
        break :blk w.array.items;
    };

    var waves: std.ArrayList([]const BatchItem) = .empty;
    for (raw_waves) |w| {
        if (w != .array) return .{ .err = try std.fmt.allocPrint(a, "invalid batch spec {s}: wave must be array", .{path}) };
        var items: std.ArrayList(BatchItem) = .empty;
        for (w.array.items) |it_val| {
            switch (try parseItem(a, it_val, path)) {
                .ok => |item| try items.append(a, item),
                .err => |e| return .{ .err = e },
            }
        }
        try waves.append(a, try items.toOwnedSlice(a));
    }

    return .{ .ok = .{
        .concurrency = @intCast(@min(conc_u64, std.math.maxInt(u32))),
        .waves = try waves.toOwnedSlice(a),
    } };
}

pub fn serializeSpec(a: Allocator, spec: *const BatchSpec) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\n  \"concurrency\": {d},\n  \"waves\": [", .{spec.concurrency});
    for (spec.waves, 0..) |wave, wi| {
        if (wi > 0) try out.append(a, ',');
        try out.appendSlice(a, "\n    [");
        for (wave, 0..) |item, ii| {
            if (ii > 0) try out.append(a, ',');
            try out.appendSlice(a, "\n      {\n        \"stem\": ");
            try eb.writeJsonString(&out, a, item.stem);
            try out.appendSlice(a, ",\n        \"argv\": [");
            for (item.argv, 0..) |arg, ai| {
                if (ai > 0) try out.appendSlice(a, ", ");
                try eb.writeJsonString(&out, a, arg);
            }
            try out.appendSlice(a, "],\n        \"env\": {");
            var keys: std.ArrayList([]const u8) = .empty;
            var it = item.env.iterator();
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
                try eb.writeJsonString(&out, a, item.env.get(k).?);
            }
            try out.appendSlice(a, "},\n        \"log_path\": ");
            try eb.writeJsonString(&out, a, item.log_path);
            try out.appendSlice(a, "\n      }");
        }
        try out.appendSlice(a, "\n    ]");
    }
    try out.appendSlice(a, "\n  ]\n}\n");
    return out.toOwnedSlice(a);
}

/// Read a batch report. Null when `text` is not a report or an `exit_code`
/// does not fit in 32 bits.
pub fn parseReport(a: Allocator, text: []const u8) !?BatchReport {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
    if (val != .object) return null;
    const raw_items = val.object.get("items") orelse return null;
    if (raw_items != .array) return null;
    var items: std.ArrayList(BatchItemReport) = .empty;
    for (raw_items.array.items) |it| {
        if (it != .object) return null;
        const stem = if (it.object.get("stem")) |s| (if (s == .string) s.string else return null) else return null;
        const ec = if (it.object.get("exit_code")) |v| (eb.jsonAsI64(v) orelse return null) else return null;
        const dm = if (it.object.get("duration_ms")) |v| (eb.jsonAsU64(v) orelse return null) else return null;
        const exit_code = std.math.cast(i32, ec) orelse return null;
        try items.append(a, .{ .stem = stem, .exit_code = exit_code, .duration_ms = dm });
    }
    const reason = if (val.object.get("reason")) |r| (if (r == .string) r.string else return null) else null;
    return .{ .items = try items.toOwnedSlice(a), .reason = reason };
}

pub fn serializeReport(a: Allocator, items: []const BatchItemReport, reason: ?[]const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"items\": ");
    if (items.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (items, 0..) |r, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"stem\": ");
            try eb.writeJsonString(&out, a, r.stem);
            try out.print(a, ",\n      \"exit_code\": {d},\n      \"duration_ms\": {d}\n    }}", .{ r.exit_code, r.duration_ms });
        }
        try out.appendSlice(a, "\n  ]");
    }
    if (reason) |text| {
        try out.appendSlice(a, ",\n  \"reason\": ");
        try eb.writeJsonString(&out, a, text);
    }
    try out.appendSlice(a, "\n}\n");
    return out.toOwnedSlice(a);
}

pub fn execute(a: Allocator, spec_path: []const u8, report_path: []const u8, env_map: zc.env.Env) !ExecResult {
    const raw = eb.readTextFile(a, spec_path, 64 * 1024 * 1024) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else if (err == error.NotRegularFile) "not a regular file" else @errorName(err);
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot read batch spec {s}: {s}", .{ spec_path, detail }),
        } };
    };

    const spec = switch (try parseSpec(a, raw, spec_path)) {
        .ok => |s| s,
        .err => |e| return .{ .err = .{ .code = eb.Exit.failed, .msg = e } },
    };

    installSignalHandlers();

    const max_jobs: usize = @max(spec.concurrency, 1);
    const scaled_par = try scaledParallel(a, max_jobs, env_map);

    var reports: std.ArrayList(BatchItemReport) = .empty;
    var fatal: ?[]u8 = null;

    for (spec.waves) |wave| {
        if (interruptedSig() != null or fatal != null) break;
        const workers = @max(@min(max_jobs, wave.len), 1);
        if (workers == 1) {
            for (wave) |*item| {
                if (interruptedSig() != null) break;
                switch (try runOne(a, item, 1, null, env_map)) {
                    .ok => |rep| try reports.append(a, rep),
                    .err => |msg| {
                        fatal = msg;
                        break;
                    },
                }
            }
        } else {
            const parent_bp = env_map.get("EASYBUILD_BUILDPATH") orelse "";
            if (parent_bp.len > 0) {
                var si: usize = 0;
                while (si < wave.len) : (si += 1) {
                    if (wave[si].env.contains("EASYBUILD_BUILDPATH")) continue;
                    var sj: usize = 0;
                    while (sj < si) : (sj += 1) {
                        if (wave[sj].env.contains("EASYBUILD_BUILDPATH")) continue;
                        if (std.mem.eql(u8, wave[si].stem, wave[sj].stem)) {
                            return .{ .err = .{
                                .code = eb.Exit.failed,
                                .msg = try std.fmt.allocPrint(a, "batch wave reuses stem `{s}`", .{wave[si].stem}),
                            } };
                        }
                    }
                }
            }
            const slots = try a.alloc(?BatchItemReport, wave.len);
            @memset(slots, null);
            const fatals = try a.alloc(?[]u8, wave.len);
            @memset(fatals, null);

            const WorkerCtx = struct {
                wave: []const BatchItem,
                next_idx: std.atomic.Value(usize),
                max_jobs: usize,
                scaled_par: ?[]const u8,
                env_map: zc.env.Env,
                slots: []?BatchItemReport,
                fatals: []?[]u8,

                fn workerMain(ctx: *@This()) void {
                    const pa = std.heap.page_allocator;
                    while (interruptedSig() == null) {
                        const idx = ctx.next_idx.fetchAdd(1, .acq_rel);
                        if (idx >= ctx.wave.len) break;
                        const res = runOne(pa, &ctx.wave[idx], ctx.max_jobs, ctx.scaled_par, ctx.env_map) catch |e| {
                            ctx.fatals[idx] = std.fmt.allocPrint(pa, "batch worker error: {s}", .{@errorName(e)}) catch blk: {
                                break :blk pa.dupe(u8, "batch worker error") catch null;
                            };
                            break;
                        };
                        switch (res) {
                            .ok => |rep| ctx.slots[idx] = rep,
                            .err => |msg| ctx.fatals[idx] = msg,
                        }
                    }
                }
            };

            var ctx: WorkerCtx = .{
                .wave = wave,
                .next_idx = .init(0),
                .max_jobs = max_jobs,
                .scaled_par = scaled_par,
                .env_map = env_map,
                .slots = slots,
                .fatals = fatals,
            };

            var started: usize = 0;
            var threads = try a.alloc(?std.Thread, workers);
            @memset(threads, null);
            for (0..workers) |t| {
                threads[t] = std.Thread.spawn(.{}, WorkerCtx.workerMain, .{&ctx}) catch null;
                if (threads[t] != null) started += 1;
            }
            if (started == 0 and interruptedSig() == null) {
                for (wave, 0..) |*item, idx| {
                    if (interruptedSig() != null) break;
                    const res = runOne(a, item, max_jobs, scaled_par, env_map) catch |e| {
                        fatals[idx] = std.fmt.allocPrint(a, "batch worker error: {s}", .{@errorName(e)}) catch {
                            return .{ .err = .{
                                .code = eb.Exit.failed,
                                .msg = try std.fmt.allocPrint(a, "batch worker error: {s}", .{@errorName(e)}),
                            } };
                        };
                        break;
                    };
                    switch (res) {
                        .ok => |rep| slots[idx] = rep,
                        .err => |msg| {
                            fatals[idx] = msg;
                            break;
                        },
                    }
                }
            }
            for (threads) |th| {
                if (th) |handle| handle.join();
            }
            for (fatals) |f| {
                if (f) |msg| {
                    if (fatal == null) fatal = try a.dupe(u8, msg);
                }
            }
            if (fatal == null and interruptedSig() == null) {
                for (slots, 0..) |slot, idx| {
                    if (slot == null and fatals[idx] == null) {
                        fatal = try std.fmt.allocPrint(a, "batch item `{s}` produced no result", .{wave[idx].stem});
                        break;
                    }
                }
            }
            for (slots) |slot| {
                if (slot) |rep| try reports.append(a, rep);
            }
        }
    }

    if (fatal) |msg| {
        return .{ .err = .{ .code = eb.Exit.failed, .msg = msg } };
    }

    if (interruptedSig() == null) {
        var scheduled: usize = 0;
        for (spec.waves) |w| scheduled += w.len;
        if (reports.items.len != scheduled) {
            return .{ .err = .{
                .code = eb.Exit.failed,
                .msg = try std.fmt.allocPrint(a, "batch report has {d} items, expected {d}", .{ reports.items.len, scheduled }),
            } };
        }
    }

    var first_fail: u8 = 0;
    for (reports.items) |r| {
        if (r.exit_code != 0) {
            first_fail = @intCast(@min(@max(r.exit_code, 0), 255));
            break;
        }
    }

    const json = try serializeReport(a, reports.items, null);
    if (try eb.writeAtomic(a, report_path, json)) |err_msg| {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot write batch report {s}: {s}", .{ report_path, err_msg }),
        } };
    }

    if (interruptedSig()) |sig| {
        return .{ .ok = @intCast(@min(128 + sig, 255)) };
    }
    return .{ .ok = first_fail };
}

test "parseReport refuses an exit_code wider than 32 bits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const wide = "{\"items\":[{\"stem\":\"a\",\"exit_code\":2147483648,\"duration_ms\":0}]}";
    try std.testing.expect((try parseReport(a, wide)) == null);
    const narrow = "{\"items\":[{\"stem\":\"a\",\"exit_code\":-1,\"duration_ms\":0}]}";
    const report = (try parseReport(a, narrow)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, -1), report.items[0].exit_code);
}

fn expectItemRefused(text: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    switch (try parseItem(gpa, parsed.value, "spec.json")) {
        .ok => |item| {
            gpa.free(item.argv);
            var env = item.env;
            env.deinit(gpa);
            return error.TestUnexpectedResult;
        },
        .err => |msg| {
            defer gpa.free(msg);
            try std.testing.expect(std.mem.endsWith(u8, msg, want));
        },
    }
}

test "parseItem frees a rejected argv list after an argv entry was appended" {
    try expectItemRefused(
        "{\"stem\":\"ok\",\"log_path\":\"log\",\"argv\":[\"tool\",1]}",
        "argv entry must be string",
    );
    try expectItemRefused(
        "{\"stem\":\"ok\",\"log_path\":\"log\",\"argv\":[\"tool\",\"a.eb\",false]}",
        "argv entry must be string",
    );
    try expectItemRefused(
        "{\"stem\":\"ok\",\"log_path\":\"log\",\"argv\":[\"tool\"],\"env\":[]}",
        "env must be object",
    );
}

test "parseItem frees a rejected env_map after an env entry was inserted" {
    try expectItemRefused(
        "{\"stem\":\"ok\",\"log_path\":\"log\",\"argv\":[\"tool\"],\"env\":{\"A\":\"b\",\"C\":2}}",
        "env value must be string",
    );
}

test "parseItem hands an accepted argv and env_map to the caller" {
    const gpa = std.testing.allocator;
    const text = "{\"stem\":\"ok\",\"log_path\":\"log\",\"argv\":[\"tool\",\"a.eb\"],\"env\":{\"A\":\"b\"}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    switch (try parseItem(gpa, parsed.value, "spec.json")) {
        .ok => |item| {
            defer gpa.free(item.argv);
            var env = item.env;
            defer env.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 2), item.argv.len);
            try std.testing.expectEqualStrings("a.eb", item.argv[1]);
            try std.testing.expectEqualStrings("b", env.get("A").?);
        },
        .err => |msg| {
            gpa.free(msg);
            return error.TestUnexpectedResult;
        },
    }
}

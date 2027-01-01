//! Pipeline execution engine (parity port of `src/run.rs`).
//!
//! Runs every phase in `plan.PHASES` order with direct Linux process-group
//! execution (`fork` + `setsid` + `execve` + `wait4(WNOHANG)` + single
//! `SIGTERM`/`SIGINT` forward to `-pgid`), advisory lock coordination
//! (`flock` / POSIX `fcntl(F_SETLKW)` with `O_NOFOLLOW`), source staging and
//! offline bundling, admission reservations, grouped prelude wave batching,
//! staged-rebuild refusal translation, licence application, and RFC 9162
//! input attestation.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");
const tools = @import("tools.zig");
const native_exec = @import("native_exec.zig");
const staging_mod = @import("staging.zig");
const SourceCache = @import("source_cache.zig").Cache;
const offline_mod = @import("offline.zig");
const resume_mod = @import("resume.zig");
const locked_mod = @import("locked.zig");
const env_diff_mod = @import("env_diff.zig");
const batch_mod = @import("batch.zig");
const fill_mod = @import("fill.zig");
const attest_mod = @import("attest.zig");
const summary_mod = @import("summary.zig");
const worker_status = @import("worker_status.zig");

const Allocator = std.mem.Allocator;
const Fail = plan_mod.Fail;
const Cmd = plan_mod.Cmd;
const Planner = plan_mod.Planner;
const Unit = plan_mod.Unit;

// ---------- Signal Handling ----------

var g_signal: std.atomic.Value(i32) = .init(0);

fn onSignal(sig: linux.SIG) callconv(.c) void {
    g_signal.store(@intCast(@backingInt(sig)), .seq_cst);
}

/// Catch `SIGINT` and `SIGTERM` so the active child group receives the signal
/// once and exits cleanly before `eb-pipeline` records its result and summary.
pub fn installHandlers() void {
    g_signal.store(0, .seq_cst);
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

pub fn interrupted() ?i32 {
    const s = g_signal.load(.seq_cst);
    return if (s != 0) s else null;
}

pub fn applyPendingSignal(exit_code: *i32, interrupted_by: *?[]const u8) void {
    const sig = interrupted() orelse return;
    if (sig == @as(i32, @backingInt(linux.SIG.INT))) {
        exit_code.* = eb.Exit.sigint;
        interrupted_by.* = "SIGINT";
    } else {
        exit_code.* = eb.Exit.sigterm;
        interrupted_by.* = "SIGTERM";
    }
}

// ---------- Logging & Timing ----------

pub fn logPhase(level: []const u8, phase: []const u8, target: []const u8, msg: []const u8) void {
    eb.logPrint("{s} [{s}] {s}: {s}", .{ level, phase, target, msg });
}

pub fn seconds(ns: u128) f64 {
    const s: f64 = @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
    return @round(s * 1000.0) / 1000.0;
}

// ---------- Public Result Types ----------

pub const PhaseResult = struct {
    name: []const u8,
    status: []const u8,
    exit_code: ?i32 = null,
    note: ?[]const u8 = null,
    duration_seconds: ?f64 = null,
};

pub const LineResult = struct {
    easyconfig: []const u8,
    unit: []const u8,
    phase: []const u8,
    status: []const u8,
    exit_code: ?i32 = null,
    translated_from: ?i32 = null,
    log: []const u8,
    note: ?[]const u8 = null,
    duration_seconds: ?f64 = null,
    outputs: []const []const u8 = &.{},
};

pub const AdmissionResult = struct {
    unit: []const u8,
    attempts: u32,
    outcome: []const u8,
    last_json: ?[]const u8 = null,
};

pub const RunResult = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "result",
    site: []const u8,
    target: []const u8,
    build_type: []const u8,
    run_id: []const u8,
    list: []const u8,
    log_dir: []const u8,
    started_at: []const u8,
    ended_at: []const u8,
    duration_seconds: f64 = 0.0,
    exit_code: i32 = 0,
    sharded: bool = false,
    input_digest: ?[]const u8 = null,
    package_plan_digest: ?[]const u8 = null,
    input_attestation: ?attest_mod.InputAttestation = null,
    counts: std.StringArrayHashMapUnmanaged(usize) = .{},
    not_configured: []const []const u8 = &.{},
    admission: []const AdmissionResult = &.{},
    phases: []const PhaseResult = &.{},
    lines: []const LineResult = &.{},
    deselected: []const plan_mod.Deselected = &.{},
    message: ?[]const u8 = null,
    interrupted_by: ?[]const u8 = null,
    /// `--locked` refused this run. No phase started, and no result, metrics
    /// file or summary is written.
    lock_refused: bool = false,
    /// The environment changes recorded for --env-diff.
    env_diff: ?env_diff_mod.EnvDiff = null,
};

/// The units of a shard plan as the one unit of a pulled run, or the reason
/// they cannot be one.
pub const PullUnits = union(enum) { ok: []const Unit, err: []const u8 };

const DefaultPull = union(enum) { pull: []const Unit, static: []const u8 };

/// What a sharded run does when neither `--pull` nor `--static` was given.
/// It pulls when the run id is a worker name, the plan directory has the
/// `schedule.json` that `eb-stack stack fill` reads, and the units share
/// one kind of node. Otherwise it builds the units, with the reason.
fn defaultPull(
    a: Allocator,
    dir: []const u8,
    units: []const Unit,
    run_id: []const u8,
    collapse: *const fn (Allocator, []const Unit) Allocator.Error!PullUnits,
) Allocator.Error!DefaultPull {
    if (units.len == 0) return .{ .static = "building the units of the shard plan: it has none to pull" };
    if (!std.mem.eql(u8, try fill_mod.workerName(a, run_id), run_id)) {
        return .{ .static = "building the units of the shard plan: a pulled run needs a run id of at most 64 letters, digits, '.', '_' and '-'" };
    }
    const schedule = try std.fs.path.join(a, &.{ dir, "schedule.json" });
    const st = zc.fsx.statAt(zc.fsx.cwd, schedule, true) catch {
        return .{ .static = "building the units of the shard plan: it has no schedule.json for a pulled run" };
    };
    if (!st.isReg()) return .{ .static = "building the units of the shard plan: it has no schedule.json for a pulled run" };
    return switch (try collapse(a, units)) {
        .ok => |one| .{ .pull = one },
        .err => .{ .static = "building the units of the shard plan: its units do not share one kind of node, which a pulled run needs" },
    };
}

pub const Options = struct {
    dry_run: bool = false,
    shard_units: ?[]const Unit = null,
    /// Directory of the shard plan when the run pulls its tasks: one node
    /// agent builds what `eb-stack stack fill` hands it.
    pull_plan: ?[]const u8 = null,
    /// Collapses the units of a shard plan into the one unit a pulled run
    /// builds, or names why it cannot. With it, a sharded run that was not
    /// told to pull does so when `defaultPull` allows. Null keeps the units.
    pull_units: ?*const fn (Allocator, []const Unit) Allocator.Error!PullUnits = null,
    /// Directory of the supplied shard plan, for that default.
    default_pull_dir: ?[]const u8 = null,
    oom_node: ?[]const u8 = null,
    resume_prior: ?*const resume_mod.Prior = null,
    resume_refused: ?[]const u8 = null,
    plan_out: ?[]const u8 = null,
    locked: ?*const locked_mod.Saved = null,
    site_path: ?[]const u8 = null,
    list_path: ?[]const u8 = null,
    /// The environments around the site policy, when --env-diff records changes.
    env_diff: ?*const env_diff_mod.SiteEnv = null,
};

const Exec = struct {
    code: i32,
    log: []const u8,
    elapsed_ns: u128,
};

// ---------- Process-Group Execution with Clean Signal Forwarding ----------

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

/// Replace `"eb-pipeline"` in `argv` with this executable's absolute path
/// whenever it is `argv[0]` or immediately precedes an internal helper
/// subcommand. Planned JSON stays portable (`"eb-pipeline"`), while spawned
/// wrapper chains (`srun ... eb-pipeline __job-dir -- ...`) always resolve
/// even under restricted `PATH`.
pub fn substSelfArgv(a: Allocator, argv: []const []const u8) Allocator.Error![]const []const u8 {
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

fn buildChildEnv(
    a: Allocator,
    env_map: zc.env.Env,
    base_env: *const resolve.EnvMap,
    cmd_env: *const resolve.EnvMap,
    unset: []const []const u8,
) !zc.env.Builder {
    var b = try zc.env.Builder.fromEnv(a, env_map);
    for (unset) |k| b.unset(k);
    var it1 = base_env.map.iterator();
    while (it1.next()) |ent| try b.set(ent.key_ptr.*, ent.value_ptr.*);
    var it2 = cmd_env.map.iterator();
    while (it2.next()) |ent| try b.set(ent.key_ptr.*, ent.value_ptr.*);
    return b;
}

fn openLogFile(a: Allocator, path: []const u8) !union(enum) { ok: zc.sys.fd_t, err: Fail } {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) {
            native_exec.mkdirAllNative(a, dir) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail })) };
            };
        }
    }
    const fd = zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot open log {s}: {s}", .{ path, try eb.formatOsError(a, err) })) };
    };
    return .{ .ok = fd };
}

fn writeStartError(fd: zc.sys.fd_t, a: Allocator, prog: []const u8, why: []const u8) void {
    const msg = std.fmt.allocPrint(a, "cannot start {s}: {s}\n", .{ prog, why }) catch return;
    zc.sys.writeAll(fd, msg) catch {};
}

fn setNonblock(fd: zc.sys.fd_t) bool {
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(fl) != .SUCCESS) return false;
    const rc = linux.fcntl(fd, linux.F.SETFL, fl | (1 << @bitOffsetOf(linux.O, "NONBLOCK")));
    return linux.errno(rc) == .SUCCESS;
}

fn signalExit(sig: i32) i32 {
    if (sig == @as(i32, @backingInt(linux.SIG.INT))) return eb.Exit.sigint;
    return eb.Exit.sigterm;
}

fn reapChild(pid: linux.pid_t) void {
    _ = linux.kill(-pid, linux.SIG.KILL);
    var st_reap: i32 = 0;
    while (true) {
        const wrc = linux.wait4(pid, &st_reap, 0, null);
        if (linux.errno(wrc) != .INTR) break;
    }
}

fn forwardGroupSignal(pid: linux.pid_t, sig_num: i32) void {
    const sig: linux.SIG = if (sig_num == @as(i32, @backingInt(linux.SIG.INT))) .INT else .TERM;
    if (linux.errno(linux.kill(-pid, sig)) == .SRCH) {
        _ = linux.kill(pid, sig);
    }
}

fn decodeWaitStatus(status: u32) i32 {
    if ((status & 0x7f) == 0) {
        return @as(i32, linux.W.EXITSTATUS(status));
    }
    return 128 + @as(i32, @intCast(status & 0x7f));
}

fn sleepMillis(ms: u64) void {
    const ts: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    _ = linux.nanosleep(&ts, null);
}

fn allocZ(a: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    const buf = try a.allocSentinel(u8, s.len, 0);
    @memcpy(buf[0..s.len], s);
    return buf;
}

fn spawnAndWait(
    a: Allocator,
    argv: []const []const u8,
    env_b: *zc.env.Builder,
    stdout_fd: ?zc.sys.fd_t,
    stderr_fd: zc.sys.fd_t,
    capture_stdout: bool,
    worker_watch: ?*worker_status.Watch,
) !struct { code: i32, stdout: []u8 } {
    if (argv.len == 0) {
        writeStartError(stderr_fd, a, "", "empty command");
        return .{ .code = 127, .stdout = &.{} };
    }
    if (interrupted()) |sig| return .{ .code = signalExit(sig), .stdout = &.{} };
    const eff_argv = try substSelfArgv(a, argv);
    const resolved = (zc.proc.resolveExecutable(a, eff_argv[0], env_b.get("PATH")) catch |e| {
        const why = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        writeStartError(stderr_fd, a, argv[0], why);
        return .{ .code = 127, .stdout = &.{} };
    }) orelse {
        writeStartError(stderr_fd, a, argv[0], "No such file or directory");
        return .{ .code = 127, .stdout = &.{} };
    };

    const child_envp = try env_b.envp();

    const zexe = try allocZ(a, resolved);
    var zargv = try a.allocSentinel(?[*:0]const u8, eff_argv.len, null);
    for (eff_argv, 0..) |arg, i| {
        zargv[i] = (try allocZ(a, arg)).ptr;
    }

    var exec_p: [2]zc.sys.fd_t = .{ -1, -1 };
    _ = zc.sys.call(linux.pipe2, .{ &exec_p, linux.O{ .CLOEXEC = true } }) catch |e| {
        writeStartError(stderr_fd, a, argv[0], try eb.formatOsError(a, e));
        return .{ .code = 127, .stdout = &.{} };
    };
    exec_p[1] = zc.sys.keepAboveStdio(exec_p[1]) catch |e| {
        zc.sys.close(exec_p[0]);
        zc.sys.close(exec_p[1]);
        writeStartError(stderr_fd, a, argv[0], try eb.formatOsError(a, e));
        return .{ .code = 127, .stdout = &.{} };
    };

    var out_p: [2]zc.sys.fd_t = .{ -1, -1 };
    if (capture_stdout) {
        _ = zc.sys.call(linux.pipe2, .{ &out_p, linux.O{ .CLOEXEC = true } }) catch |e| {
            zc.sys.close(exec_p[0]);
            zc.sys.close(exec_p[1]);
            writeStartError(stderr_fd, a, argv[0], try eb.formatOsError(a, e));
            return .{ .code = 127, .stdout = &.{} };
        };
    }

    const child_out: zc.sys.fd_t = if (capture_stdout) out_p[1] else (stdout_fd orelse stderr_fd);
    const child_err: zc.sys.fd_t = stderr_fd;

    const fork_rc = zc.sys.call(linux.fork, .{}) catch |e| {
        zc.sys.close(exec_p[0]);
        zc.sys.close(exec_p[1]);
        if (capture_stdout) {
            zc.sys.close(out_p[0]);
            zc.sys.close(out_p[1]);
        }
        writeStartError(stderr_fd, a, argv[0], try eb.formatOsError(a, e));
        return .{ .code = 127, .stdout = &.{} };
    };

    if (fork_rc == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
        if (linux.getppid() == 1) linux.exit_group(127);
        const dfl: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.DFL },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        _ = linux.sigaction(linux.SIG.INT, &dfl, null);
        _ = linux.sigaction(linux.SIG.TERM, &dfl, null);
        _ = linux.setsid();
        zc.sys.close(exec_p[0]);
        if (capture_stdout) zc.sys.close(out_p[0]);

        const devnull = linux.openat(zc.fsx.cwd, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(devnull) == .SUCCESS) {
            const dn: zc.sys.fd_t = @intCast(devnull);
            if (dn != 0) {
                _ = linux.dup2(dn, 0);
                zc.sys.close(dn);
            }
        }
        if (child_out != 1) _ = linux.dup2(child_out, 1);
        if (child_err != 2) _ = linux.dup2(child_err, 2);

        const erc = linux.execve(zexe.ptr, zargv.ptr, child_envp);
        const err_num: u32 = @backingInt(linux.errno(erc));
        _ = linux.write(exec_p[1], std.mem.asBytes(&err_num), 4);
        linux.exit_group(127);
    }

    const pid: linux.pid_t = @intCast(fork_rc);
    zc.sys.close(exec_p[1]);
    if (capture_stdout) zc.sys.close(out_p[1]);

    // Wait for CLOEXEC pipe: 4 bytes means execve failed, 0 means setsid + execve succeeded.
    var exec_errno: u32 = 0;
    var got: usize = 0;
    var sent: i32 = 0;
    var grace: u32 = 0;
    while (got < 4) {
        if (interrupted()) |sig| {
            if (sig != sent) {
                forwardGroupSignal(pid, sig);
                sent = sig;
                grace = 0;
            } else grace += 1;
            if (grace >= 100) {
                reapChild(pid);
                zc.sys.close(exec_p[0]);
                if (capture_stdout) zc.sys.close(out_p[0]);
                return .{ .code = signalExit(sig), .stdout = &.{} };
            }
        }
        var pfd = [1]linux.pollfd{.{ .fd = exec_p[0], .events = linux.POLL.IN, .revents = 0 }};
        const prc = linux.poll(&pfd, 1, 50);
        if (linux.errno(prc) == .INTR) continue;
        if (linux.errno(prc) != .SUCCESS or prc == 0) continue;
        const rrc = linux.read(exec_p[0], std.mem.asBytes(&exec_errno)[got..].ptr, 4 - got);
        const e = linux.errno(rrc);
        if (e == .INTR) continue;
        if (e != .SUCCESS or rrc == 0) break;
        got += rrc;
    }
    zc.sys.close(exec_p[0]);

    if (got == 4) {
        if (capture_stdout) zc.sys.close(out_p[0]);
        var st_reap: i32 = 0;
        while (true) {
            const wrc = linux.wait4(pid, &st_reap, 0, null);
            if (linux.errno(wrc) != .INTR) break;
        }
        const e_enum: linux.E = @fromBackingInt(@intCast(@as(u16, @intCast(exec_errno))));
        writeStartError(stderr_fd, a, argv[0], try eb.formatErrno(a, e_enum));
        return .{ .code = 127, .stdout = &.{} };
    }

    var out_buf: std.ArrayList(u8) = .empty;
    var pipe_fd: zc.sys.fd_t = if (capture_stdout) out_p[0] else -1;
    if (pipe_fd >= 0 and !setNonblock(pipe_fd)) {
        reapChild(pid);
        zc.sys.close(pipe_fd);
        return .{ .code = 127, .stdout = &.{} };
    }
    defer if (pipe_fd >= 0) zc.sys.close(pipe_fd);

    const capture_cap: usize = 64 * 1024 * 1024;
    var status: i32 = 0;
    var tmp: [16 * 1024]u8 = undefined;
    var drained: usize = 0;

    while (true) {
        if (worker_watch) |watch| watch.poll(false);
        if (interrupted()) |sig| {
            if (sig != sent) {
                forwardGroupSignal(pid, sig);
                sent = sig;
                grace = 0;
            }
        }

        if (pipe_fd >= 0) {
            while (drained < 1024 * 1024) {
                const rrc = linux.read(pipe_fd, &tmp, tmp.len);
                const e = linux.errno(rrc);
                if (e == .INTR) continue;
                if (e == .AGAIN) break;
                if (e != .SUCCESS or rrc == 0) {
                    zc.sys.close(pipe_fd);
                    pipe_fd = -1;
                    break;
                }
                if (out_buf.items.len + rrc > capture_cap) {
                    reapChild(pid);
                    return .{ .code = eb.Exit.failed, .stdout = try out_buf.toOwnedSlice(a) };
                }
                out_buf.appendSlice(a, tmp[0..rrc]) catch |err| {
                    reapChild(pid);
                    return err;
                };
                drained += rrc;
            }
            drained = 0;
        }

        const wrc = linux.wait4(pid, &status, linux.W.NOHANG, null);
        const we = linux.errno(wrc);
        if (we == .INTR) continue;
        if (we == .SUCCESS and wrc == @as(usize, @intCast(pid))) {
            // Drain any remaining bytes from stdout pipe after child exit.
            while (pipe_fd >= 0) {
                var pfd = [1]linux.pollfd{.{ .fd = pipe_fd, .events = linux.POLL.IN, .revents = 0 }};
                const prc = linux.poll(&pfd, 1, 20);
                if (linux.errno(prc) == .INTR) continue;
                if (linux.errno(prc) != .SUCCESS or prc == 0) break;
                const rrc = linux.read(pipe_fd, &tmp, tmp.len);
                const re = linux.errno(rrc);
                if (re == .INTR) continue;
                if (re == .AGAIN) break;
                if (re != .SUCCESS or rrc == 0) {
                    zc.sys.close(pipe_fd);
                    pipe_fd = -1;
                    break;
                }
                if (out_buf.items.len + rrc > capture_cap) break;
                out_buf.appendSlice(a, tmp[0..rrc]) catch |err| {
                    reapChild(pid);
                    return err;
                };
            }
            if (worker_watch) |watch| watch.poll(true);
            return .{ .code = decodeWaitStatus(@bitCast(status)), .stdout = try out_buf.toOwnedSlice(a) };
        }
        if (we == .CHILD) {
            return .{ .code = 127, .stdout = try out_buf.toOwnedSlice(a) };
        }

        if (sent != 0) {
            grace += 1;
            if (grace >= 250) reapChild(pid);
        }
        if (pipe_fd >= 0) {
            var pfd = [1]linux.pollfd{.{ .fd = pipe_fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, 20);
        } else {
            sleepMillis(20);
        }
    }
}

pub fn execLogged(
    a: Allocator,
    cmd: *const Cmd,
    env: *const resolve.EnvMap,
    unset: []const []const u8,
    log_path: []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: i32, err: Fail } {
    if (cmd.argv.len == 0) return .{ .err = Fail.failed("empty command") };
    const log_fd = switch (try openLogFile(a, log_path)) {
        .ok => |fd| fd,
        .err => |f| return .{ .err = f },
    };
    defer zc.sys.close(log_fd);

    var env_b = try buildChildEnv(a, env_map, env, &cmd.env, unset);
    defer env_b.deinit();

    // Failure to read diagnostics must not affect the build or its exit code.
    var observed: ?worker_status.Watch = null;
    if (worker_status.wraps(cmd.argv)) {
        if (zc.sys.openat(zc.fsx.cwd, log_path, .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .CLOEXEC = true,
            .NONBLOCK = true,
        }, 0)) |read_fd| {
            observed = .{ .fd = read_fd, .command = cmd.name, .path = log_path };
        } else |_| {}
    }
    defer if (observed) |*watch| zc.sys.close(watch.fd);
    const r = try spawnAndWait(a, cmd.argv, &env_b, log_fd, log_fd, false, if (observed) |*watch| watch else null);
    return .{ .ok = r.code };
}

pub fn execCaptureStdout(
    a: Allocator,
    cmd: *const Cmd,
    env: *const resolve.EnvMap,
    unset: []const []const u8,
    stderr_log: []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: struct { code: i32, stdout: []u8 }, err: Fail } {
    if (cmd.argv.len == 0) return .{ .err = Fail.failed("empty command") };
    const err_fd = switch (try openLogFile(a, stderr_log)) {
        .ok => |fd| fd,
        .err => |f| return .{ .err = f },
    };
    defer zc.sys.close(err_fd);

    var env_b = try buildChildEnv(a, env_map, env, &cmd.env, unset);
    defer env_b.deinit();

    const r = try spawnAndWait(a, cmd.argv, &env_b, null, err_fd, true, null);
    return .{ .ok = .{ .code = r.code, .stdout = r.stdout } };
}

// ---------- Outcome Mapping, Locks & Helpers ----------

const StagedOutcome = enum { ok, refused, pending, failed };

fn mapStaged(code: i32) StagedOutcome {
    return switch (code) {
        0 => .ok,
        2 => .refused,
        75 => .pending,
        else => .failed,
    };
}

const RotateOutcome = enum { ok, locked, failed };

fn mapRotate(code: i32) RotateOutcome {
    return switch (code) {
        0 => .ok,
        75 => .locked,
        else => .failed,
    };
}

pub fn cappedWait(wait_seconds: u64, max_wait_seconds: u64) u64 {
    return @min(wait_seconds, max_wait_seconds);
}

pub fn doubledWait(wait: u64, max_wait_seconds: u64) u64 {
    return @min(wait *| 2, max_wait_seconds);
}

fn sleepInterruptible(secs: u64) bool {
    var left_ms: u64 = secs *| 1000;
    while (left_ms > 0) {
        if (interrupted() != null) return true;
        const step_ms: u64 = @min(left_ms, 50);
        sleepMillis(step_ms);
        left_ms -= step_ms;
    }
    return interrupted() != null;
}

fn lastJsonLine(a: Allocator, path: []const u8) !?[]const u8 {
    const text = eb.readTextFile(a, path, 64 * 1024 * 1024) catch return null;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(a, line);
    var idx = lines.items.len;
    while (idx > 0) {
        idx -= 1;
        const trimmed = std.mem.trim(u8, lines.items[idx], " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{') continue;
        if (std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{})) |v| {
            if (v == .object) return try a.dupe(u8, trimmed);
        } else |_| {}
    }
    return null;
}

fn heldLock(a: Allocator, path: []const u8) !?[]const u8 {
    const needle = "another eb-staged-rebuild holds the lock at ";
    const text = eb.readTextFile(a, path, 64 * 1024 * 1024) catch return null;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(a, line);
    var idx = lines.items.len;
    while (idx > 0) {
        idx -= 1;
        const l = lines.items[idx];
        if (std.mem.indexOf(u8, l, needle)) |pos| {
            return try a.dupe(u8, std.mem.trim(u8, l[pos + needle.len ..], " \t\r\n"));
        }
    }
    return null;
}

fn pathsEqualClean(a_path: []const u8, b_path: []const u8) bool {
    const a_abs = std.mem.startsWith(u8, a_path, "/");
    const b_abs = std.mem.startsWith(u8, b_path, "/");
    if (a_abs != b_abs) return false;
    var ait = std.mem.tokenizeScalar(u8, a_path, '/');
    var bit = std.mem.tokenizeScalar(u8, b_path, '/');
    while (true) {
        const na = nextCleanComponent(&ait);
        const nb = nextCleanComponent(&bit);
        if (na == null and nb == null) return true;
        if (na == null or nb == null) return false;
        if (!std.mem.eql(u8, na.?, nb.?)) return false;
    }
}

fn nextCleanComponent(it: *std.mem.TokenIterator(u8, .scalar)) ?[]const u8 {
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        return seg;
    }
    return null;
}

fn lockRefusal(
    a: Allocator,
    p: *const Planner,
    cmd: *const Cmd,
    env: *const resolve.EnvMap,
    env_map: zc.env.Env,
    log_path: []const u8,
) !?[]const u8 {
    const ROOT = "EB_STAGED_REBUILD_STATE_ROOT";
    const lock = (try heldLock(a, log_path)) orelse return null;
    const env_root: ?[]const u8 = cmd.env.get(ROOT) orelse env.get(ROOT) orelse env_map.get(ROOT);
    const ours = try p.stateRootLock(a, env_root);
    const n: u64 = if (p.site().rebuildOn()) |r| r.lock_timeout else 0;
    if (pathsEqualClean(lock, ours)) {
        return try std.fmt.allocPrint(a, "another eb-staged-rebuild holds the lock at {s}, and rebuild.lock_timeout ({d} s) ran out", .{ lock, n });
    }
    if (try p.scope.stateRoot(a) != null) {
        return try std.fmt.allocPrint(a, "another eb-staged-rebuild holds the lock at {s}", .{lock});
    }
    return try std.fmt.allocPrint(a, "another eb-staged-rebuild holds the lock at {s}, and rebuild.lock_timeout ({d} s) ran out if that is the state root's lock: rebuild.state_root is unset, and eb-pipeline cannot see a state root that a module sets in {s}", .{ lock, n, ROOT });
}

const Reservation = struct {
    path: []const u8,
    job: []const u8,
    lock: ?[]const u8,
    posix: bool,
};

fn admissionLock(a: Allocator, path: []const u8, posix: bool) !union(enum) { ok: zc.sys.fd_t, err: []u8 } {
    const fd = eb.openLock(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = try eb.formatOsError(a, err) };
    };
    if (posix) {
        var fl: linux.Flock = std.mem.zeroes(linux.Flock);
        fl.type = linux.F.WRLCK;
        fl.whence = 0; // SEEK_SET
        while (true) {
            const rc = linux.fcntl(fd, linux.F.SETLKW, @intFromPtr(&fl));
            const e = linux.errno(rc);
            if (e == .SUCCESS) return .{ .ok = fd };
            if (e == .INTR) {
                if (interrupted() != null) {
                    zc.sys.close(fd);
                    return .{ .err = try a.dupe(u8, "interrupted while waiting for the admission lock") };
                }
                continue;
            }
            zc.sys.close(fd);
            return .{ .err = try eb.formatErrno(a, e) };
        }
    } else {
        while (true) {
            const rc = linux.flock(fd, @as(i32, std.posix.LOCK.EX));
            const e = linux.errno(rc);
            if (e == .SUCCESS) return .{ .ok = fd };
            if (e == .INTR) {
                if (interrupted() != null) {
                    zc.sys.close(fd);
                    return .{ .err = try a.dupe(u8, "interrupted while waiting for the admission lock") };
                }
                continue;
            }
            zc.sys.close(fd);
            return .{ .err = try eb.formatErrno(a, e) };
        }
    }
}

fn releaseReservation(a: Allocator, r: Reservation, target: []const u8) void {
    var lock_fd: ?zc.sys.fd_t = null;
    defer if (lock_fd) |fd| zc.sys.close(fd);
    if (r.lock) |lp| {
        switch (admissionLock(a, lp, r.posix) catch return) {
            .ok => |fd| lock_fd = fd,
            .err => |e| {
                logPhase("WARN", "admission", target, std.fmt.allocPrint(a, "reservation {s} kept: cannot take the lock: {s}", .{ r.path, e }) catch "kept");
                return;
            },
        }
    }
    const text = eb.readTextFile(a, r.path, 4 * 1024 * 1024) catch |err| {
        if (zc.sys.asError(err)) |se| {
            if (se == error.NotFound) return;
            const detail = eb.formatOsError(a, se) catch @errorName(err);
            logPhase("WARN", "admission", target, std.fmt.allocPrint(a, "reservation {s} kept: {s}", .{ r.path, detail }) catch "kept");
            return;
        }
        logPhase("WARN", "admission", target, std.fmt.allocPrint(a, "reservation {s} kept: {s}", .{ r.path, @errorName(err) }) catch "kept");
        return;
    };
    const ours = blk: {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch break :blk false;
        if (v != .object) break :blk false;
        const job_val = v.object.get("job") orelse break :blk false;
        if (job_val != .string or !std.mem.eql(u8, job_val.string, r.job)) break :blk false;
        if (v.object.get("phase")) |pv| {
            if (pv != .string or !std.mem.eql(u8, pv.string, "admitted")) break :blk false;
        }
        break :blk true;
    };
    if (!ours) {
        logPhase("WARN", "admission", target, std.fmt.allocPrint(a, "reservation {s} kept: it is no longer this job's admitted reservation", .{r.path}) catch "kept");
        return;
    }
    zc.sys.unlinkat(zc.fsx.cwd, r.path, 0) catch |err| {
        if (err == error.NotFound) return;
        const detail = eb.formatOsError(a, err) catch @errorName(err);
        logPhase("WARN", "admission", target, std.fmt.allocPrint(a, "reservation {s} kept: {s}", .{ r.path, detail }) catch "kept");
        return;
    };
    logPhase("INFO", "admission", target, std.fmt.allocPrint(a, "released {s}", .{r.path}) catch "released");
}

fn holdRotateLock(a: Allocator, st: *State, path: []const u8) !union(enum) { ok: ?zc.sys.fd_t, interrupted: i32 } {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) {
            native_exec.mkdirAllNative(a, dir) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                logPhase("WARN", "logs", st.res.target, try std.fmt.allocPrint(a, "cannot lock {s}: {s}; the rotation does not wait for other runs", .{ path, detail }));
                return .{ .ok = null };
            };
        }
    }
    const fd = eb.openLock(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        logPhase("WARN", "logs", st.res.target, try std.fmt.allocPrint(a, "cannot lock {s}: {s}; the rotation does not wait for other runs", .{ path, try eb.formatOsError(a, err) }));
        return .{ .ok = null };
    };
    var waiting = false;
    while (true) {
        const rc = linux.flock(fd, @as(i32, std.posix.LOCK.SH | std.posix.LOCK.NB));
        const e = linux.errno(rc);
        if (e == .SUCCESS) return .{ .ok = fd };
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            if (!waiting) {
                logPhase("INFO", "logs", st.res.target, try std.fmt.allocPrint(a, "waiting: another run rotates and holds {s}", .{path}));
                waiting = true;
            }
            if (sleepInterruptible(1)) {
                if (try stopIfSignalled(a, st, "logs")) |c| {
                    zc.sys.close(fd);
                    return .{ .interrupted = c };
                }
            }
            continue;
        }
        zc.sys.close(fd);
        logPhase("WARN", "logs", st.res.target, try std.fmt.allocPrint(a, "cannot lock {s}: {s}; the rotation does not wait for other runs", .{ path, try eb.formatErrno(a, e) }));
        return .{ .ok = null };
    }
}

fn rotateAlone(a: Allocator, fd: zc.sys.fd_t) !union(enum) { alone: zc.sys.fd_t, busy: void, err: []u8 } {
    while (true) {
        const rc = linux.flock(fd, @as(i32, std.posix.LOCK.UN));
        const e = linux.errno(rc);
        if (e == .SUCCESS) break;
        if (e == .INTR) continue;
        zc.sys.close(fd);
        return .{ .err = try eb.formatErrno(a, e) };
    }
    while (true) {
        const rc = linux.flock(fd, @as(i32, std.posix.LOCK.EX | std.posix.LOCK.NB));
        const e = linux.errno(rc);
        if (e == .SUCCESS) return .{ .alone = fd };
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            zc.sys.close(fd);
            return .busy;
        }
        zc.sys.close(fd);
        return .{ .err = try eb.formatErrno(a, e) };
    }
}

fn writePlanFile(a: Allocator, path: []const u8, plan: *const plan_mod.Plan) !?Fail {
    const text = try plan_mod.planToJson(a, plan);
    if (try eb.writeAtomic(a, path, text)) |e| {
        return Fail.failed(try std.fmt.allocPrint(a, "cannot write plan {s}: {s}", .{ path, e }));
    }
    return null;
}

// ---------- OOM Preflight ----------

fn parseOomCount(a: Allocator, stdout: []const u8) !plan_mod.Result(usize) {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |line| {
        var ws = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = ws.next() orelse continue;
        if (std.mem.startsWith(u8, first, "oom=")) {
            if (found != null) {
                return .{ .err = Fail.failed("eb-stack stack oom printed more than one `oom=N` line") };
            }
            found = first["oom=".len..];
        }
    }
    const raw = found orelse return .{ .err = Fail.failed("eb-stack stack oom printed no `oom=N` line") };
    const n = std.fmt.parseInt(usize, raw, 10) catch {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "eb-stack stack oom printed an invalid count `oom={s}`", .{raw})) };
    };
    return .{ .ok = n };
}

fn resolveOomNode(a: Allocator, raw: []const u8, cpu_target: ?[]const u8, env_map: zc.env.Env) !union(enum) { ok: []const u8, err: Fail } {
    if (!std.mem.eql(u8, raw, "auto")) return .{ .ok = raw };

    const cores: u32 = blk: {
        const slurm_str = env_map.get("SLURM_CPUS_PER_TASK") orelse env_map.get("SLURM_CPUS_ON_NODE");
        if (slurm_str) |s| {
            const before_paren = if (std.mem.indexOfScalar(u8, s, '(')) |idx| s[0..idx] else s;
            if (std.fmt.parseInt(u32, std.mem.trim(u8, before_paren, " \t\r\n"), 10)) |n| {
                if (n > 0) break :blk n;
            } else |_| {}
        }
        const avail = std.Thread.getCpuCount() catch 0;
        if (avail > 0 and avail <= std.math.maxInt(u32)) break :blk @intCast(avail);
        return .{ .err = Fail.failed("cannot detect CPU core count for --node auto") };
    };

    const mem_mib: u64 = blk: {
        if (env_map.get("SLURM_MEM_PER_NODE")) |s| {
            if (std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t\r\n"), 10)) |m| {
                if (m > 0) break :blk m;
            } else |_| {}
        }
        if (env_map.get("SLURM_MEM_PER_CPU")) |s| {
            if (std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t\r\n"), 10)) |per_cpu| {
                if (std.math.mul(u64, per_cpu, cores)) |tot| {
                    if (tot > 0) break :blk tot;
                } else |_| {}
            } else |_| {}
        }
        if (eb.readTextFile(a, "/proc/meminfo", 1024 * 1024)) |text| {
            var lit = std.mem.splitScalar(u8, text, '\n');
            while (lit.next()) |line| {
                if (std.mem.startsWith(u8, line, "MemTotal:")) {
                    var ws = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \t\r");
                    if (ws.next()) |kb_s| {
                        if (std.fmt.parseInt(u64, kb_s, 10)) |kb| {
                            break :blk @max(kb / 1024, 1);
                        } else |_| {}
                    }
                }
            }
        } else |_| {}
        return .{ .err = Fail.failed("cannot detect memory MiB for --node auto") };
    };

    if (cpu_target) |ct| {
        if (ct.len > 0) {
            return .{ .ok = try std.fmt.allocPrint(a, "{d}:{d}:{s}", .{ cores, mem_mib, ct }) };
        }
    }
    return .{ .ok = try std.fmt.allocPrint(a, "{d}:{d}", .{ cores, mem_mib }) };
}

fn oomPreflight(
    a: Allocator,
    p: *const Planner,
    units: []const Unit,
    node: []const u8,
    log_dir: []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !plan_mod.Result(usize) {
    const resolved_node = switch (try resolveOomNode(a, node, p.scope.target.cpu_target, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };

    var yml: std.ArrayList(u8) = .empty;
    try yml.appendSlice(a, "easyconfigs:\n");
    for (units) |u| {
        for (u.lines) |l| {
            try yml.appendSlice(a, "  - ");
            try eb.writeJsonString(&yml, a, l.easyconfig);
            try yml.append(a, '\n');
        }
    }

    native_exec.mkdirAllNative(a, log_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ log_dir, detail })) };
    };
    const plan_path = try std.fs.path.join(a, &.{ log_dir, "oom-preflight.yml" });
    if (try eb.writeAtomic(a, plan_path, yml.items)) |e| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ plan_path, e })) };
    }

    const bin = tools.Tool.eb_stack.bin(p.site());
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ bin, "stack", "oom", "--easystack", plan_path, "--node", resolved_node });
    if (p.site().shards) |sh| {
        for (sh.easyconfigs) |dir| {
            try argv.appendSlice(a, &.{ "--easyconfigs", dir });
        }
    }

    const resolved = (zc.proc.resolveExecutable(a, bin, env_map.get("PATH")) catch |e| {
        const why = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot run `{s} stack oom`: {s}", .{ bin, why })) };
    }) orelse {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot run `{s} stack oom`: No such file or directory", .{bin})) };
    };

    const r = zc.proc.run(a, resolved, argv.items, envp, .{
        .stdout_limit = 64 * 1024 * 1024,
        .stderr_limit = 16 * 1024 * 1024,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |e| {
        const why = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot run `{s} stack oom`: {s}", .{ bin, why })) };
    };

    const oom_log = try std.fs.path.join(a, &.{ log_dir, "oom-preflight.log" });
    if (try eb.writeAtomic(a, oom_log, r.stdout)) |e| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ oom_log, e })) };
    }

    const code = r.term.code();
    if (code != 0) {
        const stderr_trim = std.mem.trim(u8, r.stderr, " \t\r\n");
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "eb-stack stack oom exited {d}: {s}", .{ code, stderr_trim })) };
    }
    return parseOomCount(a, r.stdout);
}

// ---------- Run State ----------

const State = struct {
    res: RunResult,
    not_configured: std.ArrayList([]const u8) = .empty,
    admission: std.ArrayList(AdmissionResult) = .empty,
    phases: std.ArrayList(PhaseResult) = .empty,
    lines: std.ArrayList(LineResult) = .empty,
    refused: bool = false,
    pending: bool = false,
    failed: bool = false,
    forced_code: ?i32 = null,
    reservation: ?Reservation = null,
    began_ns: u128,
    spent_ns: std.StringArrayHashMapUnmanaged(u128) = .{},

    fn addPhase(self: *State, a: Allocator, name: []const u8, status: []const u8, code: ?i32, note: ?[]const u8) !void {
        const dur: ?f64 = if (self.spent_ns.get(name)) |ns| seconds(ns) else null;
        try self.phases.append(a, .{
            .name = name,
            .status = status,
            .exit_code = code,
            .note = note,
            .duration_seconds = dur,
        });
    }

    fn hasPhase(self: *const State, name: []const u8) bool {
        for (self.phases.items) |ph| {
            if (std.mem.eql(u8, ph.name, name)) return true;
        }
        return false;
    }

    fn exec(
        self: *State,
        a: Allocator,
        phase: []const u8,
        cmd: *const Cmd,
        env: *const resolve.EnvMap,
        unset: []const []const u8,
        log_path: []const u8,
        env_map: zc.env.Env,
    ) !union(enum) { ok: Exec, err: Fail } {
        if (worker_status.wraps(cmd.argv)) {
            logPhase("INFO", phase, self.res.target, try std.fmt.allocPrint(a, "{s}: launching; combined stdout/stderr: {s}", .{ cmd.name, log_path }));
        }
        const t0 = eb.monoNanos();
        const code = switch (try execLogged(a, cmd, env, unset, log_path, env_map)) {
            .ok => |c| c,
            .err => |f| return .{ .err = f },
        };
        const t1 = eb.monoNanos();
        const elapsed = if (t1 >= t0) t1 - t0 else 0;
        const gop = try self.spent_ns.getOrPut(a, phase);
        if (gop.found_existing) {
            gop.value_ptr.* +|= elapsed;
        } else {
            gop.value_ptr.* = elapsed;
        }
        return .{ .ok = .{ .code = code, .log = log_path, .elapsed_ns = elapsed } };
    }
};

fn stopIfSignalled(a: Allocator, st: *State, phase: []const u8) !?i32 {
    const sig = interrupted() orelse return null;
    const is_int = sig == @as(i32, @backingInt(linux.SIG.INT));
    const name: []const u8 = if (is_int) "SIGINT" else "SIGTERM";
    const code: i32 = if (is_int) eb.Exit.sigint else eb.Exit.sigterm;
    logPhase("WARN", phase, st.res.target, try std.fmt.allocPrint(a, "{s} received; child ended, stopping", .{name}));
    st.res.interrupted_by = name;
    try st.addPhase(a, phase, "interrupted", null, null);
    st.forced_code = code;
    return code;
}

fn phaseIndex(name: []const u8) usize {
    for (plan_mod.PHASES, 0..) |p, idx| {
        if (std.mem.eql(u8, p, name)) return idx;
    }
    return plan_mod.PHASES.len;
}

fn buildPhaseOutcome(statuses: []const []const u8, refused: bool, pending: bool) struct { status: []const u8, note: ?[]const u8 } {
    var has_failed = false;
    var has_success = false;
    var all_skipped = true;
    for (statuses) |s| {
        if (std.mem.eql(u8, s, "failed")) has_failed = true;
        if (std.mem.eql(u8, s, "success")) has_success = true;
        if (!std.mem.eql(u8, s, "skipped")) all_skipped = false;
    }
    if (has_failed) return .{ .status = "failed", .note = null };
    if (refused and all_skipped) return .{ .status = "skipped", .note = "admission refused before any build line started" };
    if (refused and !has_success) return .{ .status = "refused", .note = null };
    if (pending) return .{ .status = "pending", .note = null };
    return .{ .status = "ok", .note = null };
}

fn finishState(a: Allocator, st: *State, forced: ?i32) !RunResult {
    if (st.reservation) |r| {
        st.reservation = null;
        releaseReservation(a, r, st.res.target);
    }
    st.res.ended_at = try eb.nowUtcRfc3339(a);
    const now = eb.monoNanos();
    st.res.duration_seconds = seconds(if (now >= st.began_ns) now - st.began_ns else 0);

    var counts: std.StringArrayHashMapUnmanaged(usize) = .{};
    for (st.lines.items) |l| {
        const gop = try counts.getOrPut(a, l.status);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
    }
    st.res.counts = counts;

    std.mem.sort(PhaseResult, st.phases.items, {}, struct {
        fn lt(_: void, x: PhaseResult, y: PhaseResult) bool {
            return phaseIndex(x.name) < phaseIndex(y.name);
        }
    }.lt);

    st.res.not_configured = try st.not_configured.toOwnedSlice(a);
    st.res.admission = try st.admission.toOwnedSlice(a);
    st.res.phases = try st.phases.toOwnedSlice(a);
    st.res.lines = try st.lines.toOwnedSlice(a);

    st.res.exit_code = if (forced orelse st.forced_code) |c|
        c
    else if (st.failed)
        eb.Exit.failed
    else if (st.refused)
        eb.Exit.refused
    else if (st.pending)
        eb.Exit.tempfail
    else
        eb.Exit.ok;

    return st.res;
}

fn containsStr(slice: []const []const u8, needle: []const u8) bool {
    for (slice) |s| if (std.mem.eql(u8, s, needle)) return true;
    return false;
}

fn makeRouteDirs(a: Allocator, p: *const Planner, role: resolve.Role, phase: []const u8) void {
    if (role != .cpu) return;
    const dirs = p.scope.routeDirs(a, phase) catch return;
    for (dirs) |d| {
        native_exec.mkdirAllNative(a, d) catch {};
    }
}

fn noteSkipped(
    a: Allocator,
    st: *State,
    units: []const Unit,
    unit_stems: []const []const []const u8,
    fetch_failed: []const []const u8,
    from_unit: usize,
    from_line: usize,
    p: *const Planner,
) !void {
    if (from_unit >= units.len) return;
    for (units[from_unit..], from_unit..) |u, ui| {
        const ss = unit_stems[ui];
        const start = if (ui == from_unit) from_line else 0;
        if (start >= u.lines.len) continue;
        for (u.lines[start..], ss[start..]) |l, s| {
            if (containsStr(fetch_failed, s)) continue;
            try st.lines.append(a, .{
                .easyconfig = l.easyconfig,
                .unit = u.name,
                .phase = "build",
                .status = "skipped",
                .log = try p.logStdout(a, s),
                .note = "interrupted before this line started",
            });
        }
    }
}

fn noteSkippedUnitAndAfter(
    a: Allocator,
    st: *State,
    units: []const Unit,
    unit_stems: []const []const []const u8,
    fetch_failed: []const []const u8,
    from_unit: usize,
    handled: *const std.AutoHashMapUnmanaged(usize, void),
    p: *const Planner,
) !void {
    if (from_unit < units.len) {
        const u = units[from_unit];
        const ss = unit_stems[from_unit];
        for (u.lines, ss, 0..) |l, s, li| {
            if (handled.contains(li) or containsStr(fetch_failed, s)) continue;
            try st.lines.append(a, .{
                .easyconfig = l.easyconfig,
                .unit = u.name,
                .phase = "build",
                .status = "skipped",
                .log = try p.logStdout(a, s),
                .note = "interrupted before this line started",
            });
        }
    }
    try noteSkipped(a, st, units, unit_stems, fetch_failed, from_unit + 1, 0, p);
}

fn moveOrCopyLog(a: Allocator, src: []const u8, dst: []const u8) bool {
    _ = zc.fsx.statAt(zc.fsx.cwd, src, false) catch return false;
    var za: [zc.sys.path_max:0]u8 = undefined;
    var zb: [zc.sys.path_max:0]u8 = undefined;
    const zsrc = zc.sys.z(&za, src) catch return false;
    const zdst = zc.sys.z(&zb, dst) catch return false;
    if (zc.sys.call(linux.renameat, .{ zc.fsx.cwd, zsrc.ptr, zc.fsx.cwd, zdst.ptr })) |_| {
        return true;
    } else |_| {}
    const bytes = eb.readTextFile(a, src, 256 * 1024 * 1024) catch return false;
    if ((eb.writeAtomic(a, dst, bytes) catch return false) == null) {
        zc.sys.unlinkat(zc.fsx.cwd, src, 0) catch {};
        return true;
    }
    return false;
}

fn failLicence(a: Allocator, st: *State, lr: *LineResult, target: []const u8, s: []const u8, why: []const u8) !void {
    logPhase("ERROR", "licences", target, try std.fmt.allocPrint(a, "{s}: {s}", .{ s, why }));
    if (std.mem.eql(u8, lr.status, "success")) {
        lr.status = "failed";
        st.failed = true;
    }
    lr.note = if (lr.note) |prev|
        try std.fmt.allocPrint(a, "{s}; {s}", .{ prev, why })
    else
        why;
}

fn applyLicence(
    a: Allocator,
    st: *State,
    p: *const Planner,
    l: list_mod.ListLine,
    exec_line: list_mod.ListLine,
    s: []const u8,
    lr: *LineResult,
    env: *const resolve.EnvMap,
    unset: []const []const u8,
    log_dir: []const u8,
    target: []const u8,
    env_map: zc.env.Env,
) !void {
    const code_str = if (lr.exit_code) |c| try std.fmt.allocPrint(a, "{d}", .{c}) else "";
    const cmd = switch (try p.licenceApplyCmd(a, l, exec_line, s, lr.status, code_str)) {
        .ok => |maybe| maybe orelse return,
        .err => |f| {
            try failLicence(a, st, lr, target, s, f.msg);
            return;
        },
    };
    const llog = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "{s}.licence-apply.log", .{s}) });
    switch (try st.exec(a, "licences", &cmd, env, unset, llog, env_map)) {
        .ok => |x| {
            if (x.code == 0) {
                logPhase("INFO", "licences", target, try std.fmt.allocPrint(a, "{s}: applied", .{s}));
            } else {
                try failLicence(a, st, lr, target, s, try std.fmt.allocPrint(a, "licences.apply exited {d}", .{x.code}));
            }
        },
        .err => |f| try failLicence(a, st, lr, target, s, f.msg),
    }
}

const LineFinalize = struct {
    p: *const Planner,
    unit_name: []const u8,
    line: list_mod.ListLine,
    run: list_mod.ListLine,
    stem: []const u8,
    cmd: *const Cmd,
    env: *const resolve.EnvMap,
    unset: []const []const u8,
    log_dir: []const u8,
    target: []const u8,
    keep_failed: bool,
    dispatched: bool,
    mode_file: []const u8,
    code: i32,
    elapsed_ns: u128,
    log_path: []const u8,
    override_note: ?[]const u8 = null,
    env_map: zc.env.Env,
};

fn finalizeBuiltLine(a: Allocator, st: *State, ctx: *const LineFinalize) !void {
    const p = ctx.p;
    const l = ctx.line;
    const s = ctx.stem;

    const staged = blk: {
        if (!ctx.dispatched) break :blk false;
        const m = eb.readTextFile(a, ctx.mode_file, 1024) catch break :blk false;
        break :blk std.mem.eql(u8, std.mem.trim(u8, m, " \t\r\n"), "staged");
    };
    if (ctx.dispatched) {
        zc.sys.unlinkat(zc.fsx.cwd, ctx.mode_file, 0) catch {};
        if (!staged) {
            logPhase("WARN", "build", ctx.target, try std.fmt.allocPrint(a, "{s}: {s}", .{ s, try p.plainRebuildReason(a, l) }));
        }
    }

    var lr: LineResult = .{
        .easyconfig = l.easyconfig,
        .unit = ctx.unit_name,
        .phase = "build",
        .status = "success",
        .exit_code = ctx.code,
        .translated_from = null,
        .log = ctx.log_path,
        .note = ctx.override_note orelse (if (staged) "ran through eb-staged-rebuild" else null),
        .duration_seconds = seconds(ctx.elapsed_ns),
        .outputs = &.{},
    };

    if (interrupted() != null) {
        const sig = interrupted().?;
        lr.status = "interrupted";
        lr.exit_code = signalExit(sig);
        lr.note = ctx.override_note orelse "interrupted";
        st.forced_code = lr.exit_code;
    } else if (ctx.code != 0) {
        const outcome: StagedOutcome = if (staged) mapStaged(ctx.code) else .failed;
        var detail: ?[]const u8 = null;
        switch (outcome) {
            .refused => {
                lr.status = "refused";
                lr.translated_from = ctx.code;
                lr.exit_code = eb.Exit.refused;
                detail = try lockRefusal(a, p, ctx.cmd, ctx.env, ctx.env_map, ctx.log_path);
                lr.note = if (detail) |d|
                    try std.fmt.allocPrint(a, "eb-staged-rebuild exit 2: {s}; translated to refused (78)", .{d})
                else
                    "eb-staged-rebuild exit 2 is a refusal; translated to refused (78)";
                st.refused = true;
            },
            .pending => {
                lr.status = "pending";
                lr.note = "eb-staged-rebuild exit 75: a required ledger event is pending";
                st.pending = true;
            },
            else => {
                lr.status = "failed";
                st.failed = true;
            },
        }
        const detail_suffix = if (detail) |d| try std.fmt.allocPrint(a, ": {s}", .{d}) else "";
        logPhase("ERROR", "build", ctx.target, try std.fmt.allocPrint(a, "{s}: {s} (exit {d}){s}", .{ s, lr.status, ctx.code, detail_suffix }));

        if (interrupted() == null and ctx.keep_failed and std.mem.eql(u8, lr.status, "failed")) {
            const code_str = try std.fmt.allocPrint(a, "{d}", .{ctx.code});
            switch (try p.keepFailedCmd(a, s, code_str)) {
                .ok => |kc| {
                    const klog = try std.fs.path.join(a, &.{ ctx.log_dir, try std.fmt.allocPrint(a, "{s}.keep-logs.log", .{s}) });
                    switch (try st.exec(a, "logs", &kc, ctx.env, ctx.unset, klog, ctx.env_map)) {
                        .ok => |k| {
                            if (k.code != 0) {
                                logPhase("WARN", "logs", ctx.target, try std.fmt.allocPrint(a, "{s}: eb-keep-logs failed exited {d}", .{ s, k.code }));
                            }
                        },
                        .err => |f| logPhase("WARN", "logs", ctx.target, f.msg),
                    }
                },
                .err => {},
            }
        }
    } else if (try p.missingModule(a, l)) |missing| {
        lr.status = "failed";
        logPhase("ERROR", "build", ctx.target, try std.fmt.allocPrint(a, "{s}: failed: {s}", .{ s, missing }));
        lr.note = missing;
        st.failed = true;
    } else {
        if (p.site().resumeOn() != null) {
            lr.outputs = try p.declaredOutputs(a, l);
        }
        logPhase("INFO", "build", ctx.target, try std.fmt.allocPrint(a, "{s}: ok", .{s}));
    }

    if (interrupted() == null) {
        try applyLicence(a, st, p, l, ctx.run, s, &lr, ctx.env, ctx.unset, ctx.log_dir, ctx.target, ctx.env_map);
    }
    try st.lines.append(a, lr);
}

fn convertBatchSpec(a: Allocator, src: *const plan_mod.BatchSpec) !batch_mod.BatchSpec {
    var waves: std.ArrayList([]const batch_mod.BatchItem) = .empty;
    for (src.waves) |w| {
        var items: std.ArrayList(batch_mod.BatchItem) = .empty;
        for (w) |it| {
            try items.append(a, .{
                .stem = it.stem,
                .argv = it.argv,
                .env = it.env.map,
                .log_path = it.log_path,
            });
        }
        try waves.append(a, try items.toOwnedSlice(a));
    }
    return .{
        .concurrency = src.concurrency,
        .waves = try waves.toOwnedSlice(a),
    };
}

const PullSpec = union(enum) { ok: []u8, err: []u8 };

/// The spec file of the node agent: each item of `bspec` under the id of
/// the task of `plan_dir/schedule.json` whose line it builds.
fn pullSpecJson(
    a: Allocator,
    plan_dir: []const u8,
    bspec: *const batch_mod.BatchSpec,
    u: *const Unit,
    indices: []const usize,
    ss: []const []const u8,
) !PullSpec {
    const tasks = switch (try fill_mod.scheduleTasks(a, plan_dir)) {
        .ok => |t| t,
        .err => |m| return .{ .err = m },
    };
    var out: std.ArrayList(fill_mod.SpecTask) = .empty;
    for (bspec.waves) |wave| {
        for (wave) |item| {
            var raw: ?[]const u8 = null;
            for (indices) |li| {
                if (std.mem.eql(u8, ss[li], item.stem)) raw = u.lines[li].raw;
            }
            const line = raw orelse continue;
            const task = fill_mod.taskOfLine(tasks, line) orelse {
                return .{ .err = try std.fmt.allocPrint(a, "no task of {s}/schedule.json names the line {s}", .{ plan_dir, line }) };
            };
            for (out.items) |seen| {
                if (std.mem.eql(u8, seen.task, task)) {
                    return .{ .err = try std.fmt.allocPrint(a, "task {s} of {s}/schedule.json names two lines of this run", .{ task, plan_dir }) };
                }
            }
            try out.append(a, .{ .task = task, .item = item });
        }
    }
    if (out.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "no task of {s}/schedule.json names a line of this run", .{plan_dir}) };
    }
    return .{ .ok = try fill_mod.serializeSpec(a, out.items) };
}

const UnreportedPull = enum { elsewhere, agent_failed };

/// An unreported line is elsewhere when the agent exits 0, and names that
/// exit when the agent fails.
fn unreportedPull(agent_code: i32) UnreportedPull {
    return if (agent_code == 0) .elsewhere else .agent_failed;
}

test "an unreported pull line is elsewhere only when the agent exits 0" {
    try std.testing.expectEqual(UnreportedPull.elsewhere, unreportedPull(0));
    try std.testing.expectEqual(UnreportedPull.agent_failed, unreportedPull(1));
    try std.testing.expectEqual(UnreportedPull.agent_failed, unreportedPull(3));
}

// ---------- Main Execution Engine ----------

pub fn run(
    a: Allocator,
    planner_in: *const Planner,
    lines: []const list_mod.ListLine,
    opts: *const Options,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !RunResult {
    var owned = planner_in.*;
    const p = &owned;
    const site = p.site();
    const target = p.scope.target.name;
    const env = try p.scope.env(a);
    const unset_env = try p.scope.eessiUnsetEnv(a);
    const log_dir = try p.scope.logDir(a);

    var st: State = .{
        .res = .{
            .schema_version = 1,
            .kind = "result",
            .site = site.site.name,
            .target = target,
            .build_type = p.scope.buildName(),
            .run_id = p.scope.run_id,
            .list = p.list_path,
            .log_dir = log_dir,
            .started_at = try eb.nowUtcRfc3339(a),
            .ended_at = "",
            .package_plan_digest = if (p.package_plan_input) |inp| inp.digest else null,
        },
        .began_ns = eb.monoNanos(),
    };
    defer if (st.reservation) |r| {
        st.reservation = null;
        releaseReservation(a, r, target);
    };
    var diff_base: resolve.EnvMap = .{};
    if (opts.env_diff) |site_env| {
        diff_base = try env_diff_mod.snapshot(a, env_map);
        st.res.env_diff = try env_diff_mod.record(a, site_env, &diff_base, unset_env, &.{});
    }

    // 1. Pre-existing resume refusal
    if (opts.resume_refused) |msg| {
        logPhase("ERROR", "shard", target, msg);
        try st.addPhase(a, "shard", "refused", eb.Exit.refused, msg);
        st.res.message = msg;
        return finishState(a, &st, eb.Exit.refused);
    }

    // 2. Build plan
    var plan = switch (try plan_mod.buildPlan(a, p, lines, opts.shard_units)) {
        .ok => |pl| pl,
        .err => |f| {
            st.res.message = f.msg;
            return finishState(a, &st, f.code);
        },
    };
    if (opts.env_diff) |site_env| {
        st.res.env_diff = try env_diff_mod.record(a, site_env, &diff_base, unset_env, plan.phases);
    }

    if (opts.locked) |sv| {
        switch (try locked_mod.check(a, sv, p, lines, opts.shard_units, &plan, env_map, envp)) {
            .ok => {},
            .err => |f| {
                st.res.message = f.msg;
                st.res.exit_code = f.code;
                st.res.lock_refused = true;
                return st.res;
            },
        }
    }

    // 3. Dry run
    const resume_preview = opts.dry_run and opts.resume_prior != null;
    if (opts.dry_run and !resume_preview) {
        if (opts.plan_out) |po| {
            if (try writePlanFile(a, po, &plan)) |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        for (plan.phases) |ph| {
            if (!std.mem.eql(u8, ph.status, "planned")) {
                try out.print(a, "# [{s}] {s}\n", .{ ph.name, ph.status });
                continue;
            }
            for (ph.commands) |c| {
                try out.print(a, "[{s}] {s}\n", .{ ph.name, try plan_mod.shellLine(a, &c) });
            }
        }
        if (try eb.writeStdoutChecked(a, out.items)) |e| {
            st.res.message = e;
            return finishState(a, &st, eb.Exit.failed);
        }
        logPhase("INFO", "run", target, "dry run: nothing executed");
        return finishState(a, &st, null);
    }

    // 4. Input attestation (RFC 9162) before --plan-out and before any command
    if (if (resume_preview) null else site.attestOn()) |conf| {
        if (p.package_plan_input != null) {
            st.res.message = "attest needs --list";
            return finishState(a, &st, eb.Exit.usage);
        }
        const site_path = p.scope.site_file orelse {
            st.res.message = "attest needs the site file path";
            return finishState(a, &st, eb.Exit.usage);
        };
        const req: attest_mod.Request = .{
            .site = site,
            .attest = conf,
            .site_path = site_path,
            .site_bytes = p.scope.site_bytes,
            .list_path = p.list_path,
            .lines = lines,
            .target = target,
        };
        switch (try attest_mod.append(a, &req, env_map, envp)) {
            .ok => |att| {
                var att_buf: std.ArrayList(u8) = .empty;
                try attest_mod.writeAttestationJson(&att_buf, a, &att, 1);
                plan.input_attestation_json = try att_buf.toOwnedSlice(a);
                st.res.input_attestation = att;
            },
            .err => |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
        }
    }

    // 5. --plan-out before any phase command starts
    if (opts.plan_out) |po| {
        if (try writePlanFile(a, po, &plan)) |f| {
            st.res.message = f.msg;
            return finishState(a, &st, f.code);
        }
    }

    // 6. Record not-configured and refused phases from the plan
    for (plan.phases) |ph| {
        if (std.mem.eql(u8, ph.status, "not configured")) {
            logPhase("INFO", ph.name, target, "not configured");
            try st.not_configured.append(a, ph.name);
            try st.addPhase(a, ph.name, "not configured", null, null);
        } else if (std.mem.eql(u8, ph.status, "refused")) {
            const msg = ph.reason orelse "";
            logPhase("ERROR", ph.name, target, msg);
            try st.addPhase(a, ph.name, "refused", eb.Exit.refused, msg);
            st.res.message = msg;
            return finishState(a, &st, eb.Exit.refused);
        }
    }

    // 7. Admission job_id_env preflight
    if (site.admissionOn()) |adm_conf| {
        if (!resume_preview and adm_conf.observesQuota() and adm_conf.reservations != null) {
            const v = env_map.get(adm_conf.job_id_env);
            if (v != null and plan_mod.validJobId(v.?)) {
                p.job_id = v.?;
            } else {
                const msg = try std.fmt.allocPrint(a, "admission: {s} is unset or not a positive integer without a leading zero", .{adm_conf.job_id_env});
                logPhase("ERROR", "preflight", target, msg);
                try st.addPhase(a, "preflight", "refused", eb.Exit.refused, msg);
                st.res.message = msg;
                return finishState(a, &st, eb.Exit.refused);
            }
        }
    }

    // 8. Shards runtime env preflight
    if (opts.shard_units == null) {
        if (site.shardsOn()) |sh| {
            var vars: resolve.EnvMap = .{};
            const groups = [_]struct { key: []const u8, names: []const []const u8 }{
                .{ .key = "installed_modules_dirs_from_env", .names = sh.installed_modules_dirs_from_env },
                .{ .key = "easyconfigs_from_env", .names = sh.easyconfigs_from_env },
                .{ .key = "build_robot_paths_from_env", .names = sh.build_robot_paths_from_env },
            };
            for (groups) |g| {
                for (g.names) |n| {
                    if (env_map.get(n)) |val| {
                        try vars.put(a, n, val);
                    } else {
                        const msg = try std.fmt.allocPrint(a, "shards.{s}: {s} is unset", .{ g.key, n });
                        logPhase("ERROR", "preflight", target, msg);
                        try st.addPhase(a, "preflight", "refused", eb.Exit.refused, msg);
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.refused);
                    }
                }
            }
            p.runtime_env = vars;
        }
    }

    // 9. OOM preflight
    if (if (resume_preview) null else opts.oom_node) |node| {
        const oom_units: []const Unit = if (opts.shard_units) |su| su else blk: {
            const sel = switch (try p.selectLines(a, lines)) {
                .ok => |v| v,
                .err => |f| {
                    st.res.message = f.msg;
                    return finishState(a, &st, f.code);
                },
            };
            const single = try a.alloc(Unit, 1);
            single[0] = .{
                .name = "all",
                .kind = .all,
                .role = .build,
                .lines = sel.kept,
            };
            break :blk single;
        };
        var any_lines = false;
        for (oom_units) |u| if (u.lines.len > 0) {
            any_lines = true;
            break;
        };
        if (any_lines) {
            switch (try oomPreflight(a, p, oom_units, node, log_dir, env_map, envp)) {
                .ok => |count| {
                    if (count == 0) {
                        logPhase("INFO", "preflight", target, try std.fmt.allocPrint(a, "eb-stack found no OOM risks for node {s}", .{node}));
                    } else {
                        const msg = try std.fmt.allocPrint(a, "OOM preflight found {d} risk(s) for node {s}; build skipped", .{ count, node });
                        logPhase("ERROR", "preflight", target, msg);
                        try st.addPhase(a, "preflight", "refused", eb.Exit.refused, msg);
                        var oom_stems: plan_mod.StemSeq = .{};
                        for (oom_units) |u| {
                            for (u.lines) |l| {
                                const s = try oom_stems.next(a, l.easyconfig);
                                try st.lines.append(a, .{
                                    .easyconfig = l.easyconfig,
                                    .unit = u.name,
                                    .phase = "build",
                                    .status = "skipped",
                                    .log = try p.logStdout(a, s),
                                    .note = msg,
                                });
                            }
                        }
                        try st.addPhase(a, "build", "skipped", null, msg);
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.refused);
                    }
                },
                .err => |f| {
                    logPhase("ERROR", "preflight", target, f.msg);
                    try st.addPhase(a, "preflight", "failed", eb.Exit.failed, f.msg);
                    st.res.message = f.msg;
                    return finishState(a, &st, eb.Exit.failed);
                },
            }
        }
    }

    try st.addPhase(a, "preflight", "ok", null, null);
    if (site.licencesOn() != null) {
        try st.addPhase(a, "licences", "ok", null, null);
    }

    // 10. Shared rotation lock for the whole run
    var rotate_lock_fd: ?zc.sys.fd_t = null;
    defer if (rotate_lock_fd) |fd| zc.sys.close(fd);
    if (if (resume_preview) null else try p.rotateLock(a)) |rl_path| {
        switch (try holdRotateLock(a, &st, rl_path)) {
            .ok => |mfd| rotate_lock_fd = mfd,
            .interrupted => |c| return finishState(a, &st, c),
        }
    }

    // 11. Line selection and selected/easystack list file write
    const sel = switch (try p.selectLines(a, lines)) {
        .ok => |v| v,
        .err => |f| {
            st.res.message = f.msg;
            return finishState(a, &st, f.code);
        },
    };
    const kept = sel.kept;
    const deselected = sel.deselected;
    const sel_path = try p.selectedListPath(a);
    const has_select = sel_path != null;
    const write_list_path = sel_path orelse try p.easystackListPath(a);
    if (write_list_path) |wlp| {
        var text: std.ArrayList(u8) = .empty;
        for (kept) |l| {
            try text.appendSlice(a, l.raw);
            try text.append(a, '\n');
        }
        if (std.fs.path.dirname(wlp)) |dir| {
            if (dir.len > 0) {
                native_exec.mkdirAllNative(a, dir) catch |err| {
                    const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                    const msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ wlp, detail });
                    logPhase("ERROR", "preflight", target, msg);
                    st.res.message = msg;
                    return finishState(a, &st, eb.Exit.failed);
                };
            }
        }
        if (try eb.writeAtomic(a, wlp, text.items)) |e| {
            const msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ wlp, e });
            logPhase("ERROR", "preflight", target, msg);
            st.res.message = msg;
            return finishState(a, &st, eb.Exit.failed);
        }
    }
    if (deselected.len > 0) {
        logPhase("INFO", "build", target, try std.fmt.allocPrint(a, "{d} line(s) deselected for this target", .{deselected.len}));
    }
    st.res.deselected = deselected;

    // 12. Resume input identity (`stack order --hashes-out`)
    if (site.resumeOn() != null and kept.len > 0) {
        switch (try p.orderCmd(a, kept)) {
            .err => |f| {
                logPhase("ERROR", "shard", target, f.msg);
                try st.addPhase(a, "shard", "failed", f.code, f.msg);
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
            .ok => |cmd| {
                const hashes = try resume_mod.hashesPath(a, log_dir);
                const order_log = try std.fs.path.join(a, &.{ log_dir, "order.log" });
                const ex = switch (try st.exec(a, "shard", &cmd, &env, unset_env, order_log, env_map)) {
                    .ok => |e| e,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                if (try stopIfSignalled(a, &st, "shard")) |c| return finishState(a, &st, c);
                if (ex.code != 0) {
                    const code: i32 = if (ex.code == 2) eb.Exit.usage else eb.Exit.failed;
                    const msg = try std.fmt.allocPrint(a, "stack order exited {d} (see {s})", .{ ex.code, ex.log });
                    logPhase("ERROR", "shard", target, msg);
                    try st.addPhase(a, "shard", "failed", ex.code, msg);
                    st.res.message = msg;
                    return finishState(a, &st, code);
                }
                switch (try resume_mod.digestFromLog(a, ex.log, hashes)) {
                    .ok => |dig| {
                        if (opts.resume_prior) |prior| {
                            if (!std.mem.eql(u8, prior.digest, dig)) {
                                const msg = try std.fmt.allocPrint(a, "input digest mismatch: prior result has {s}, this plan has {s}", .{ prior.digest, dig });
                                logPhase("ERROR", "shard", target, msg);
                                try st.addPhase(a, "shard", "refused", eb.Exit.refused, msg);
                                st.res.message = msg;
                                return finishState(a, &st, eb.Exit.refused);
                            }
                        }
                        logPhase("INFO", "shard", target, "recorded the input identity");
                        st.res.input_digest = dig;
                    },
                    .err => |f| {
                        const status: []const u8 = if (f.code == eb.Exit.refused) "refused" else "failed";
                        logPhase("ERROR", "shard", target, f.msg);
                        try st.addPhase(a, "shard", status, f.code, f.msg);
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                }
            },
        }
    }

    // 13. Shard phase
    var units: []const Unit = blk: {
        if (opts.shard_units) |saved| {
            st.res.sharded = true;
            try st.addPhase(a, "shard", "ok", 0, "reused the supplied shard plan");
            break :blk saved;
        }
        if (has_select and kept.len == 0) break :blk &.{};
        const single = try a.alloc(Unit, 1);
        single[0] = .{
            .name = "all",
            .kind = .all,
            .role = .build,
            .lines = kept,
        };
        break :blk single;
    };

    if (opts.shard_units == null and units.len > 0) {
        if (site.shardsOn()) |sh| {
            const cmd = switch (try p.shardCmd(a)) {
                .ok => |c| c,
                .err => |f| {
                    st.res.message = f.msg;
                    return finishState(a, &st, f.code);
                },
            };
            for (try p.missingInstalledModulesDirs(a)) |d| {
                logPhase("WARN", "shard", target, try std.fmt.allocPrint(a, "{s} does not exist; no module counts as installed there", .{d}));
            }
            logPhase("INFO", "shard", target, try std.fmt.allocPrint(a, "planning {d} shards", .{sh.count}));
            const shard_log = try std.fs.path.join(a, &.{ log_dir, "shard.log" });
            const ex = switch (try st.exec(a, "shard", &cmd, &env, unset_env, shard_log, env_map)) {
                .ok => |e| e,
                .err => |f| {
                    st.res.message = f.msg;
                    return finishState(a, &st, f.code);
                },
            };
            if (try stopIfSignalled(a, &st, "shard")) |c| return finishState(a, &st, c);
            if (ex.code == 0) {
                switch (try plan_mod.readUnits(a, try p.shardDir(a))) {
                    .ok => |u| {
                        if (u.len > 0) {
                            units = u;
                            st.res.sharded = true;
                            try st.addPhase(a, "shard", "ok", 0, null);
                        } else {
                            try st.addPhase(a, "shard", "ok", 0, "plan holds no lines; building the list as one unit");
                        }
                    },
                    .err => |f| {
                        logPhase("ERROR", "shard", target, f.msg);
                        try st.addPhase(a, "shard", "failed", 0, f.msg);
                        st.res.message = f.msg;
                        return finishState(a, &st, eb.Exit.failed);
                    },
                }
            } else if (ex.code == sh.planner_exit_unsharded) {
                logPhase("INFO", "shard", target, try std.fmt.allocPrint(a, "planner declined to shard (exit {d}); building unsharded", .{ex.code}));
                try st.addPhase(a, "shard", "unsharded", ex.code, try std.fmt.allocPrint(a, "exit {d} is shards.planner_exit_unsharded: planner declined to shard; plan built unsharded", .{ex.code}));
            } else {
                const code: i32 = if (ex.code == 2) eb.Exit.usage else eb.Exit.failed;
                const msg = try std.fmt.allocPrint(a, "stack shard exited {d} (see {s})", .{ ex.code, ex.log });
                logPhase("ERROR", "shard", target, msg);
                try st.addPhase(a, "shard", "failed", ex.code, msg);
                st.res.message = msg;
                return finishState(a, &st, code);
            }
        } else if (site.resumeOn()) |rc| {
            if (rc.shards >= 2) {
                const unsharded: i32 = if (site.shards) |sh| sh.planner_exit_unsharded else 3;
                const cmd = switch (try p.boundaryShardCmd(a)) {
                    .ok => |c| c,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                logPhase("INFO", "shard", target, try std.fmt.allocPrint(a, "planning {d} shards", .{rc.shards}));
                const shard_log = try std.fs.path.join(a, &.{ log_dir, "shard.log" });
                const ex = switch (try st.exec(a, "shard", &cmd, &env, unset_env, shard_log, env_map)) {
                    .ok => |e| e,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                if (try stopIfSignalled(a, &st, "shard")) |c| return finishState(a, &st, c);
                if (ex.code == 0) {
                    switch (try plan_mod.readUnits(a, try p.shardDir(a))) {
                        .ok => |u| {
                            if (u.len > 0) {
                                units = u;
                                st.res.sharded = true;
                                try st.addPhase(a, "shard", "ok", 0, null);
                            } else {
                                try st.addPhase(a, "shard", "ok", 0, "plan holds no lines; building the list as one unit");
                            }
                        },
                        .err => |f| {
                            logPhase("ERROR", "shard", target, f.msg);
                            try st.addPhase(a, "shard", "failed", 0, f.msg);
                            st.res.message = f.msg;
                            return finishState(a, &st, eb.Exit.failed);
                        },
                    }
                } else if (ex.code == unsharded) {
                    logPhase("INFO", "shard", target, try std.fmt.allocPrint(a, "planner declined to shard (exit {d}); building unsharded", .{ex.code}));
                    try st.addPhase(a, "shard", "unsharded", ex.code, try std.fmt.allocPrint(a, "exit {d} means the plan was built unsharded; plan built unsharded", .{ex.code}));
                } else {
                    const code: i32 = if (ex.code == 2) eb.Exit.usage else eb.Exit.failed;
                    const msg = try std.fmt.allocPrint(a, "stack shard exited {d} (see {s})", .{ ex.code, ex.log });
                    logPhase("ERROR", "shard", target, msg);
                    try st.addPhase(a, "shard", "failed", ex.code, msg);
                    st.res.message = msg;
                    return finishState(a, &st, code);
                }
            }
        }
    }

    // A run that has a shard plan pulls its tasks through one node agent,
    // unless it was told to keep the units or the plan cannot be pulled.
    var pull_dir: ?[]const u8 = opts.pull_plan;
    if (pull_dir == null and st.res.sharded) {
        if (opts.pull_units) |collapse| {
            const dir = opts.default_pull_dir orelse try p.shardDir(a);
            switch (try defaultPull(a, dir, units, p.scope.run_id, collapse)) {
                .pull => |one| {
                    units = one;
                    pull_dir = dir;
                    logPhase("INFO", "shard", target, "the shard plan has schedule.json: one node agent pulls its tasks (--static builds the units)");
                },
                .static => |why| logPhase("INFO", "shard", target, why),
            }
        }
    }

    if (site.resumeOn() != null and st.res.input_digest != null and !st.hasPhase("shard")) {
        try st.addPhase(a, "shard", "ok", 0, "recorded the input identity");
    }

    // 14. Units to skip on resume
    var skip: std.StringHashMapUnmanaged(void) = .{};
    if (opts.resume_prior) |prior| {
        var slices: std.ArrayList(resume_mod.UnitSlice) = .empty;
        for (units) |u| try slices.append(a, .{ .name = u.name, .lines = u.lines });
        skip = try resume_mod.unitsToSkip(a, slices.items, prior);
    }

    if (resume_preview) {
        var out: std.ArrayList(u8) = .empty;
        for (units) |u| {
            try out.print(a, "[resume] {s}: {s}\n", .{ u.name, resume_mod.previewWord(skip.contains(u.name)) });
        }
        if (try eb.writeStdoutChecked(a, out.items)) |e| {
            st.res.message = e;
            return finishState(a, &st, eb.Exit.failed);
        }
        logPhase("INFO", "run", target, "dry run: resume preview");
        return finishState(a, &st, null);
    }

    // 15. Route receipt digest for CPU-role units
    var has_cpu_role = false;
    for (units) |u| if (u.role == .cpu) {
        has_cpu_role = true;
        break;
    };
    if (has_cpu_role) {
        if (p.scope.target.route) |rt| {
            if (std.mem.eql(u8, rt.kind, "command")) {
                if (rt.receipt_digest_env) |n| {
                    if (env_map.get(n)) |v| {
                        if (v.len > 0) {
                            p.route_digest = v;
                        } else {
                            const msg = try std.fmt.allocPrint(a, "route.receipt_digest_env: {s} is unset or empty", .{n});
                            logPhase("ERROR", "build", target, msg);
                            try st.addPhase(a, "build", "refused", eb.Exit.refused, msg);
                            st.res.message = msg;
                            return finishState(a, &st, eb.Exit.refused);
                        }
                    } else {
                        const msg = try std.fmt.allocPrint(a, "route.receipt_digest_env: {s} is unset or empty", .{n});
                        logPhase("ERROR", "build", target, msg);
                        try st.addPhase(a, "build", "refused", eb.Exit.refused, msg);
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.refused);
                    }
                }
            }
        }
    }

    // 16. Precompute deterministic stems for every unit/line
    var stem_seq: plan_mod.StemSeq = .{};
    var unit_stems_list: std.ArrayList([]const []const u8) = .empty;
    for (units) |u| {
        var ss: std.ArrayList([]const u8) = .empty;
        for (u.lines) |l| try ss.append(a, try stem_seq.next(a, l.easyconfig));
        try unit_stems_list.append(a, try ss.toOwnedSlice(a));
    }
    const unit_stems = unit_stems_list.items;

    // 17. Sources phase (staging + offline bundle + probe/fetch)
    var fetch_failed: std.ArrayList([]const u8) = .empty;
    if (site.sourcesOn()) |sources_conf| {
        const spaths = try p.scope.sourcePaths(a);
        var staging: ?staging_mod.Staging = null;
        defer if (staging) |*sg| sg.close(a);
        if (spaths.len > 0) {
            switch (try staging_mod.Staging.open(a, spaths[0])) {
                .ok => |opened| {
                    for (opened.notes) |n| logPhase("INFO", "sources", target, n);
                    staging = opened.staging;
                },
                .err => |msg| {
                    logPhase("ERROR", "sources", target, msg);
                    try st.addPhase(a, "sources", "failed", eb.Exit.failed, msg);
                    st.res.message = msg;
                    return finishState(a, &st, eb.Exit.failed);
                },
            }
        }

        const source_cache: ?SourceCache = if (sources_conf.cache) |conf|
            SourceCache.open(a, conf, spaths, p.scope.buildName()) catch |err| {
                const msg = try std.fmt.allocPrint(a, "cannot open source cache {s}: {s}", .{ conf.root, @errorName(err) });
                logPhase("ERROR", "sources", target, msg);
                try st.addPhase(a, "sources", "failed", eb.Exit.failed, msg);
                st.res.message = msg;
                return finishState(a, &st, eb.Exit.failed);
            }
        else
            null;
        defer if (source_cache) |*cache| cache.close();

        var any_failed = false;
        var bundle_lines: std.ArrayList(list_mod.ListLine) = .empty;
        for (units) |u| try bundle_lines.appendSlice(a, u.lines);

        const planner_cmds = switch (try p.offlinePlannerCmds(a, bundle_lines.items)) {
            .ok => |cs| cs,
            .err => |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
        };

        if (p.offline_bundle) |bundle| {
            if (try offline_mod.prepare(a, bundle)) |e| {
                st.res.message = e;
                return finishState(a, &st, eb.Exit.failed);
            }
            const planner_dir = try std.fs.path.join(a, &.{ bundle, "planner" });
            native_exec.mkdirAllNative(a, planner_dir) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                st.res.message = try std.fmt.allocPrint(a, "cannot create offline planner directory {s}: {s}", .{ planner_dir, detail });
                return finishState(a, &st, eb.Exit.failed);
            };
        }

        for (planner_cmds, 0..) |cmd, idx| {
            const plog = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "offline-planner-{d:0>2}.log", .{idx + 1}) });
            const ex = switch (try st.exec(a, "sources", &cmd, &env, unset_env, plog, env_map)) {
                .ok => |e| e,
                .err => |f| {
                    st.res.message = f.msg;
                    return finishState(a, &st, f.code);
                },
            };
            if (try stopIfSignalled(a, &st, "sources")) |c| return finishState(a, &st, c);
            if (ex.code != 0) {
                const msg = try std.fmt.allocPrint(a, "{s} exited {d} (see {s})", .{ cmd.name, ex.code, ex.log });
                logPhase("ERROR", "sources", target, msg);
                try st.addPhase(a, "sources", "failed", ex.code, msg);
                st.res.message = msg;
                return finishState(a, &st, eb.Exit.failed);
            }
            if (p.offline_bundle) |bundle| {
                if (std.mem.indexOfAny(u8, cmd.name, "/\\") != null or std.mem.eql(u8, cmd.name, "..") or cmd.name.len == 0) {
                    st.res.message = try std.fmt.allocPrint(a, "planner command `{s}` is not a single path segment", .{cmd.name});
                    return finishState(a, &st, eb.Exit.refused);
                }
                const safe_name = try a.dupe(u8, cmd.name);
                for (safe_name) |*ch| if (ch.* == ':') {
                    ch.* = '-';
                };
                const copy_dst = try std.fs.path.join(a, &.{
                    bundle,
                    "planner",
                    try std.fmt.allocPrint(a, "call-{d:0>2}-{s}.log", .{ idx + 1, safe_name }),
                });
                const bytes = eb.readTextFile(a, ex.log, 64 * 1024 * 1024) catch |err| {
                    const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                    st.res.message = try std.fmt.allocPrint(a, "cannot copy planner log to {s}: {s}", .{ copy_dst, detail });
                    return finishState(a, &st, eb.Exit.failed);
                };
                if (try eb.writeAtomic(a, copy_dst, bytes)) |e| {
                    st.res.message = try std.fmt.allocPrint(a, "cannot copy planner log to {s}: {s}", .{ copy_dst, e });
                    return finishState(a, &st, eb.Exit.failed);
                }
            }
        }

        for (units, unit_stems) |u, ss| {
            if (skip.contains(u.name) and p.offline_bundle == null) continue;
            for (u.lines, ss) |l, s| {
                makeRouteDirs(a, p, u.role, "sources");
                var invalid_probe = false;
                const direct = [_][]const u8{l.easyconfig};
                var selected: []const []const u8 = &direct;
                const ex: Exec = step: {
                    const made: plan_mod.Result(Cmd) = if (p.offline_bundle != null)
                        try p.prefetchCmd(a, l, s, u.role)
                    else blk: {
                        const probe_cmd = switch (try p.probeCmd(a, l, s, u.role)) {
                            .ok => |c| c,
                            .err => |f| {
                                st.res.message = f.msg;
                                return finishState(a, &st, f.code);
                            },
                        };
                        const probe_log = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "{s}.probe.log", .{s}) });
                        const pex = switch (try st.exec(a, "sources", &probe_cmd, &env, unset_env, probe_log, env_map)) {
                            .ok => |e| e,
                            .err => |f| {
                                st.res.message = f.msg;
                                return finishState(a, &st, f.code);
                            },
                        };
                        if (pex.code != 0 or interrupted() != null) break :step pex;
                        const output = eb.readTextFile(a, pex.log, 64 * 1024 * 1024) catch |err| {
                            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                            st.res.message = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ pex.log, detail });
                            return finishState(a, &st, eb.Exit.failed);
                        };
                        const parsed_recipes = plan_mod.missingRecipes(a, output) catch |err| switch (err) {
                            error.IncompleteProbe => {
                                invalid_probe = true;
                                var failed = pex;
                                failed.code = eb.Exit.failed;
                                break :step failed;
                            },
                            else => return err,
                        };
                        var recipes: std.ArrayList([]const u8) = .empty;
                        try recipes.appendSlice(a, parsed_recipes);
                        if (plan_mod.lineForces(l) and !containsStr(recipes.items, l.easyconfig)) {
                            try recipes.insert(a, 0, l.easyconfig);
                        }
                        if (recipes.items.len == 0) {
                            logPhase("INFO", "sources", target, try std.fmt.allocPrint(a, "{s}: every module of its closure is installed; nothing to fetch", .{s}));
                            if (try stopIfSignalled(a, &st, "sources")) |c| {
                                try st.lines.append(a, .{
                                    .easyconfig = l.easyconfig,
                                    .unit = u.name,
                                    .phase = "sources",
                                    .status = "interrupted",
                                    .exit_code = c,
                                    .log = pex.log,
                                    .note = "interrupted",
                                });
                                try fetch_failed.append(a, s);
                                try noteSkipped(a, &st, units, unit_stems, fetch_failed.items, 0, 0, p);
                                return finishState(a, &st, c);
                            }
                            continue;
                        }
                        selected = recipes.items;
                        break :blk try p.fetchMissingCmd(a, l, s, u.role, recipes.items);
                    };

                    var cmd = switch (made) {
                        .ok => |c| c,
                        .err => |f| {
                            st.res.message = f.msg;
                            return finishState(a, &st, f.code);
                        },
                    };
                    if (staging) |*sg| {
                        const search = try sg.searchPath(a, spaths);
                        try cmd.env.put(a, "EASYBUILD_SOURCEPATH", search);
                        try cmd.env.put(a, "EASYBUILD_SOURCEPATH_DATA", search);
                    }
                    if (source_cache) |*cache| {
                        if (try cache.apply(a, selected, .restore)) |msg| {
                            logPhase("ERROR", "sources", target, msg);
                            try st.addPhase(a, "sources", "failed", eb.Exit.failed, msg);
                            st.res.message = msg;
                            return finishState(a, &st, eb.Exit.failed);
                        }
                    }
                    const fetch_log = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "{s}.fetch.log", .{s}) });
                    break :step switch (try st.exec(a, "sources", &cmd, &env, unset_env, fetch_log, env_map)) {
                        .ok => |e| e,
                        .err => |f| {
                            st.res.message = f.msg;
                            return finishState(a, &st, f.code);
                        },
                    };
                };

                if (try stopIfSignalled(a, &st, "sources")) |c| {
                    try st.lines.append(a, .{
                        .easyconfig = l.easyconfig,
                        .unit = u.name,
                        .phase = "sources",
                        .status = "failed",
                        .exit_code = c,
                        .log = ex.log,
                        .note = "source fetch interrupted",
                        .duration_seconds = seconds(ex.elapsed_ns),
                    });
                    st.failed = true;
                    try fetch_failed.append(a, s);
                    try noteSkipped(a, &st, units, unit_stems, fetch_failed.items, 0, 0, p);
                    return finishState(a, &st, c);
                }
                if (ex.code != 0) {
                    any_failed = true;
                    try fetch_failed.append(a, s);
                    const msg = if (invalid_probe)
                        try std.fmt.allocPrint(a, "{s}: incomplete --missing-modules report in {s}", .{ s, ex.log })
                    else
                        try std.fmt.allocPrint(a, "{s}: fetch exited {d}", .{ s, ex.code });
                    logPhase("ERROR", "sources", target, msg);
                    try st.lines.append(a, .{
                        .easyconfig = l.easyconfig,
                        .unit = u.name,
                        .phase = "sources",
                        .status = "failed",
                        .exit_code = ex.code,
                        .log = ex.log,
                        .note = if (invalid_probe) msg else "source fetch failed; line not built",
                        .duration_seconds = seconds(ex.elapsed_ns),
                    });
                    st.failed = true;
                }
                if (staging) |*sg| {
                    const invalid = if (ex.code == 0 and source_cache != null)
                        try source_cache.?.checkFetch(a, selected, sg.dir)
                    else
                        null;
                    const sg_err: ?[]u8 = if (invalid != null) invalid else if (ex.code == 0) switch (try sg.promote(a)) {
                        .ok => null,
                        .err => |e| e,
                    } else try sg.clear(a);
                    const cache_err = if (sg_err == null and ex.code == 0 and source_cache != null)
                        try source_cache.?.apply(a, selected, .publish)
                    else
                        null;
                    if (sg_err orelse cache_err) |msg| {
                        logPhase("ERROR", "sources", target, msg);
                        try st.addPhase(a, "sources", "failed", eb.Exit.failed, msg);
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.failed);
                    }
                }
            }
        }

        if (try stopIfSignalled(a, &st, "sources")) |c| return finishState(a, &st, c);
        if (!any_failed) {
            if (p.offline_bundle) |bundle| {
                switch (try offline_mod.writeBundle(a, bundle, &p.scope, sources_conf.assets)) {
                    .ok => |manifest| logPhase("INFO", "sources", target, try std.fmt.allocPrint(a, "wrote offline bundle {s} with {d} file(s)", .{ bundle, manifest.files.len })),
                    .err => |msg| {
                        logPhase("ERROR", "sources", target, msg);
                        try st.addPhase(a, "sources", "failed", eb.Exit.failed, msg);
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.failed);
                    },
                }
            }
        }
        try st.addPhase(a, "sources", if (any_failed) "failed" else "ok", null, null);
        if (any_failed and p.offline_bundle != null) {
            st.res.message = "source prefetch failed; no offline bundle was published";
            return finishState(a, &st, eb.Exit.failed);
        }
    }

    // 18. Admission and builds, unit by unit
    const adm_active: ?*const schema.Admission = if (site.admissionOn()) |a_conf|
        (if (a_conf.observesQuota() and a_conf.reservations != null) a_conf else null)
    else
        null;
    const keep_failed = if (site.logsOn()) |lc| lc.keep_failed else false;
    var stopped = false;

    for (units, unit_stems, 0..) |u, ss, ui| {
        if (stopped) {
            for (u.lines, ss) |l, s| {
                try st.lines.append(a, .{
                    .easyconfig = l.easyconfig,
                    .unit = u.name,
                    .phase = "build",
                    .status = "skipped",
                    .log = try p.logStdout(a, s),
                    .note = "an earlier unit was refused",
                });
            }
            continue;
        }
        if (skip.contains(u.name)) {
            for (u.lines, ss) |l, s| {
                const outputs: []const []const u8 = if (opts.resume_prior) |pr|
                    resume_mod.outputsFor(pr, l.easyconfig)
                else
                    &.{};
                logPhase("INFO", "build", target, try std.fmt.allocPrint(a, "{s}: resumed; outputs still present", .{s}));
                try st.lines.append(a, .{
                    .easyconfig = l.easyconfig,
                    .unit = u.name,
                    .phase = "build",
                    .status = "skipped",
                    .log = try p.logStdout(a, s),
                    .note = "resumed: the unit succeeded and its outputs are still present",
                    .outputs = outputs,
                });
            }
            continue;
        }

        if (adm_active) |adm| {
            const fp = u.admittedFootprint(adm.default_footprint);
            const cmd = switch (try p.admissionCmd(a, u.name, fp)) {
                .ok => |c| c,
                .err => |f| {
                    st.res.message = f.msg;
                    return finishState(a, &st, f.code);
                },
            };
            var attempt: u32 = 0;
            var wait = cappedWait(adm.wait_seconds, adm.max_wait_seconds);
            var kind: []const u8 = "failed";
            var adm_note: ?[]const u8 = null;
            var last: ?[]const u8 = null;
            var code: i32 = eb.Exit.failed;

            while (true) {
                attempt += 1;
                if (std.mem.indexOfAny(u8, u.name, "/\\") != null or std.mem.eql(u8, u.name, "..") or u.name.len == 0) {
                    st.res.message = try std.fmt.allocPrint(a, "unit `{s}` is not a single path segment", .{u.name});
                    return finishState(a, &st, eb.Exit.refused);
                }
                const alog = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "admission-{s}.{d}.log", .{ u.name, attempt }) });
                const ex = switch (try st.exec(a, "admission", &cmd, &env, unset_env, alog, env_map)) {
                    .ok => |e| e,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                if (ex.code == 0) {
                    if (p.job_id) |job| {
                        st.reservation = .{
                            .path = try std.fs.path.join(a, &.{
                                adm.reservations orelse "",
                                try std.fmt.allocPrint(a, "{s}.json", .{job}),
                            }),
                            .job = job,
                            .lock = adm.lock,
                            .posix = std.mem.eql(u8, adm.lock_kind, "posix"),
                        };
                    }
                    logPhase("INFO", "admission", target, try std.fmt.allocPrint(a, "{s} admitted on attempt {d}", .{ u.name, attempt }));
                    kind = "admitted";
                    code = 0;
                    last = try lastJsonLine(a, ex.log);
                    if (try stopIfSignalled(a, &st, "admission")) |c| return finishState(a, &st, c);
                    break;
                }
                if (try stopIfSignalled(a, &st, "admission")) |c| return finishState(a, &st, c);
                last = try lastJsonLine(a, ex.log);
                if (ex.code == 78) {
                    if (attempt >= adm.attempts) {
                        kind = "refused";
                        code = eb.Exit.refused;
                        break;
                    }
                    logPhase("WARN", "admission", target, try std.fmt.allocPrint(a, "{s} refused on attempt {d} of {d}; waiting {d}s", .{ u.name, attempt, adm.attempts, wait }));
                    if (sleepInterruptible(wait)) {
                        if (try stopIfSignalled(a, &st, "admission")) |c| return finishState(a, &st, c);
                    }
                    wait = doubledWait(wait, adm.max_wait_seconds);
                } else if (ex.code != 2 and last == null) {
                    // A step that exits without the JSON line `stack admit`
                    // always prints never ran it: retry it like a refusal.
                    if (attempt >= adm.attempts) {
                        kind = "failed";
                        code = eb.Exit.failed;
                        adm_note = try std.fmt.allocPrint(a, "the admission step never started (exit {d}) in {d} attempts", .{ ex.code, attempt });
                        last = null;
                        break;
                    }
                    logPhase("WARN", "admission", target, try std.fmt.allocPrint(a, "{s}: the admission step did not start (exit {d}) on attempt {d} of {d}; waiting {d}s", .{ u.name, ex.code, attempt, adm.attempts, wait }));
                    if (sleepInterruptible(wait)) {
                        if (try stopIfSignalled(a, &st, "admission")) |c| return finishState(a, &st, c);
                    }
                    wait = doubledWait(wait, adm.max_wait_seconds);
                } else {
                    kind = "failed";
                    code = if (ex.code == 2) eb.Exit.usage else eb.Exit.failed;
                    adm_note = try std.fmt.allocPrint(a, "stack admit exited {d}", .{ex.code});
                    break;
                }
            }

            try st.admission.append(a, .{
                .unit = u.name,
                .attempts = attempt,
                .outcome = kind,
                .last_json = last,
            });
            if (!std.mem.eql(u8, kind, "admitted")) {
                const msg = if (std.mem.eql(u8, kind, "refused"))
                    try std.fmt.allocPrint(a, "admission refused after {d} attempts: {s}", .{ attempt, last orelse "(no JSON line)" })
                else
                    try std.fmt.allocPrint(a, "admission failed: {s}", .{adm_note orelse ""});
                logPhase("ERROR", "admission", target, msg);
                try st.addPhase(a, "admission", kind, code, msg);
                st.res.message = msg;
                if (std.mem.eql(u8, kind, "refused")) {
                    st.refused = true;
                    stopped = true;
                    for (u.lines, ss) |l, s| {
                        try st.lines.append(a, .{
                            .easyconfig = l.easyconfig,
                            .unit = u.name,
                            .phase = "build",
                            .status = "skipped",
                            .log = try p.logStdout(a, s),
                            .note = "admission refused",
                        });
                    }
                    continue;
                }
                return finishState(a, &st, code);
            }
        }

        // Active lines in this unit (not failed during sources)
        var active_indices: std.ArrayList(usize) = .empty;
        for (0..u.lines.len) |li| {
            if (!containsStr(fetch_failed.items, ss[li])) try active_indices.append(a, li);
        }
        const batches: []const plan_mod.BuildBatch = if (pull_dir != null and active_indices.items.len > 0) blk: {
            const wave = try a.alloc([]const usize, 1);
            wave[0] = try a.dupe(usize, active_indices.items);
            const one = try a.alloc(plan_mod.BuildBatch, 1);
            one[0] = .{ .index = 0, .waves = wave, .verified_waves = false };
            break :blk one;
        } else try p.unitBatches(a, &u, active_indices.items);
        var handled: std.AutoHashMapUnmanaged(usize, void) = .{};

        for (batches) |batch| {
            const indices = try batch.lineIndices(a);
            if (interrupted() != null) {
                try noteSkippedUnitAndAfter(a, &st, units, unit_stems, fetch_failed.items, ui, &handled, p);
                break;
            }
            makeRouteDirs(a, p, u.role, "build");
            if (indices.len == 1 and pull_dir == null) {
                const li = indices[0];
                const l = u.lines[li];
                const s = ss[li];
                const dispatched = try p.isStaged(a, l);
                const mode_file = try p.rebuildModeFile(a, s);
                if (dispatched) zc.sys.unlinkat(zc.fsx.cwd, mode_file, 0) catch {};
                const run_line = u.execLine(li);
                const cmd = switch (try p.buildCmd(a, u.role, l, run_line, s)) {
                    .ok => |c| c,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                if (try p.inPlaceReason(a, l)) |w| {
                    logPhase("WARN", "build", target, try std.fmt.allocPrint(a, "{s}: {s}", .{ s, w }));
                }
                logPhase("INFO", "build", target, try std.fmt.allocPrint(a, "{s}: start", .{s}));
                const ex = switch (try st.exec(a, "build", &cmd, &env, unset_env, try p.logStdout(a, s), env_map)) {
                    .ok => |e| e,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                try finalizeBuiltLine(a, &st, &.{
                    .p = p,
                    .unit_name = u.name,
                    .line = l,
                    .run = run_line,
                    .stem = s,
                    .cmd = &cmd,
                    .env = &env,
                    .unset = unset_env,
                    .log_dir = log_dir,
                    .target = target,
                    .keep_failed = keep_failed,
                    .dispatched = dispatched,
                    .mode_file = mode_file,
                    .code = ex.code,
                    .elapsed_ns = ex.elapsed_ns,
                    .log_path = ex.log,
                    .env_map = env_map,
                });
                try handled.put(a, li, {});
            } else {
                const batch_dir = try p.batchDir(a, u.name, batch.index);
                eb.removeTree(a, batch_dir);
                native_exec.mkdirAllNative(a, batch_dir) catch |err| {
                    const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                    st.res.message = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ batch_dir, detail });
                    return finishState(a, &st, eb.Exit.failed);
                };
                var dispatched_flags = try a.alloc(bool, indices.len);
                for (indices, 0..) |li, idx| {
                    const l = u.lines[li];
                    const s = ss[li];
                    const dispatched = try p.isStaged(a, l);
                    if (dispatched) zc.sys.unlinkat(zc.fsx.cwd, try p.rebuildModeFile(a, s), 0) catch {};
                    if (try p.inPlaceReason(a, l)) |w| {
                        logPhase("WARN", "build", target, try std.fmt.allocPrint(a, "{s}: {s}", .{ s, w }));
                    }
                    dispatched_flags[idx] = dispatched;
                }
                const spec = switch (try p.buildBatchSpec(a, &u, &batch, ss)) {
                    .ok => |v| v,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                const spec_path = try p.batchSpecPath(a, u.name, batch.index);
                const report_path = try p.batchReportPath(a, u.name, batch.index);
                zc.sys.unlinkat(zc.fsx.cwd, report_path, 0) catch |err| switch (err) {
                    error.NotFound => {},
                    else => {
                        const detail = eb.formatOsError(a, err) catch @errorName(err);
                        st.res.message = try std.fmt.allocPrint(a, "cannot remove {s}: {s}", .{ report_path, detail });
                        return finishState(a, &st, eb.Exit.failed);
                    },
                };
                const bspec = try convertBatchSpec(a, &spec);
                const spec_json = if (pull_dir) |pd| switch (try pullSpecJson(a, pd, &bspec, &u, indices, ss)) {
                    .ok => |json| json,
                    .err => |msg| {
                        st.res.message = msg;
                        return finishState(a, &st, eb.Exit.failed);
                    },
                } else try batch_mod.serializeSpec(a, &bspec);
                if (try eb.writeAtomic(a, spec_path, spec_json)) |e| {
                    st.res.message = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ spec_path, e });
                    return finishState(a, &st, eb.Exit.failed);
                }
                const runner_bin = (try eb.selfExePath(a)) orelse "eb-pipeline";
                const cmd_result = if (pull_dir) |pd|
                    try p.buildFillCmd(a, &u, &batch, runner_bin, pd, try fill_mod.workerName(a, p.scope.run_id))
                else
                    try p.buildBatchCmd(a, &u, &batch, ss, runner_bin);
                const cmd = switch (cmd_result) {
                    .ok => |c| c,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                const concurrency = p.batchConcurrency(&batch);
                logPhase("INFO", "build", target, try std.fmt.allocPrint(a, "batch {s}#{d}: start ({d} lines, {d} wave(s), concurrency={d})", .{ u.name, batch.index, indices.len, batch.waves.len, concurrency }));
                const batch_log = try p.batchLogStdout(a, u.name, batch.index);
                if (worker_status.wraps(cmd.argv)) {
                    logPhase("INFO", "build", target, try std.fmt.allocPrint(a, "batch {s}#{d}: per-build stdout/stderr under {s}/*.stdout.log", .{ u.name, batch.index, batch_dir }));
                }
                const ex = switch (try st.exec(a, "build", &cmd, &env, unset_env, batch_log, env_map)) {
                    .ok => |e| e,
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                };
                var report_by_stem: std.StringHashMapUnmanaged(batch_mod.BatchItemReport) = .{};
                var agent_reason: []const u8 = "";
                if (eb.readTextFile(a, report_path, 64 * 1024 * 1024)) |rtxt| {
                    if (try batch_mod.parseReport(a, rtxt)) |rep| {
                        for (rep.items) |it| try report_by_stem.put(a, it.stem, it);
                        if (rep.reason) |text| agent_reason = try std.fmt.allocPrint(a, ": {s}", .{text});
                    }
                } else |_| {}

                for (indices, dispatched_flags) |li, dispatched| {
                    const l = u.lines[li];
                    const s = ss[li];
                    const mode_file = try p.rebuildModeFile(a, s);
                    const src_log = try std.fs.path.join(a, &.{ batch_dir, try std.fmt.allocPrint(a, "{s}.stdout.log", .{s}) });
                    const dst_log = try p.logStdout(a, s);
                    const moved_log = moveOrCopyLog(a, src_log, dst_log);
                    var line_cmd = cmd;
                    for (spec.waves) |wave| {
                        for (wave) |item| {
                            if (std.mem.eql(u8, item.stem, s)) {
                                line_cmd = .{
                                    .name = try std.fmt.allocPrint(a, "build:{s}", .{s}),
                                    .argv = item.argv,
                                    .env = item.env,
                                };
                            }
                        }
                    }
                    if (report_by_stem.get(s)) |rep| {
                        try finalizeBuiltLine(a, &st, &.{
                            .p = p,
                            .unit_name = u.name,
                            .line = l,
                            .run = u.execLine(li),
                            .stem = s,
                            .cmd = &line_cmd,
                            .env = &env,
                            .unset = unset_env,
                            .log_dir = log_dir,
                            .target = target,
                            .keep_failed = keep_failed,
                            .dispatched = dispatched,
                            .mode_file = mode_file,
                            .code = rep.exit_code,
                            .elapsed_ns = rep.duration_ms *| 1_000_000,
                            .log_path = if (moved_log) dst_log else ex.log,
                            .env_map = env_map,
                        });
                    } else if (interrupted() != null) {
                        try finalizeBuiltLine(a, &st, &.{
                            .p = p,
                            .unit_name = u.name,
                            .line = l,
                            .run = u.execLine(li),
                            .stem = s,
                            .cmd = &line_cmd,
                            .env = &env,
                            .unset = unset_env,
                            .log_dir = log_dir,
                            .target = target,
                            .keep_failed = keep_failed,
                            .dispatched = dispatched,
                            .mode_file = mode_file,
                            .code = signalExit(interrupted().?),
                            .elapsed_ns = ex.elapsed_ns,
                            .log_path = if (moved_log) dst_log else ex.log,
                            .override_note = "interrupted during batch",
                            .env_map = env_map,
                        });
                    } else if (pull_dir != null) {
                        if (ex.code != 0) st.failed = true;
                        try st.lines.append(a, .{
                            .easyconfig = l.easyconfig,
                            .unit = u.name,
                            .phase = "build",
                            .status = "skipped",
                            .log = dst_log,
                            .note = switch (unreportedPull(ex.code)) {
                                .elsewhere => "not built by this node: another node built it, or it was built before this run",
                                .agent_failed => try std.fmt.allocPrint(a, "not started by this node; the node agent exited {d}{s}", .{ ex.code, agent_reason }),
                            },
                        });
                    } else {
                        const fail_code: i32 = if (ex.code != 0) ex.code else eb.Exit.failed;
                        try finalizeBuiltLine(a, &st, &.{
                            .p = p,
                            .unit_name = u.name,
                            .line = l,
                            .run = u.execLine(li),
                            .stem = s,
                            .cmd = &line_cmd,
                            .env = &env,
                            .unset = unset_env,
                            .log_dir = log_dir,
                            .target = target,
                            .keep_failed = keep_failed,
                            .dispatched = dispatched,
                            .mode_file = mode_file,
                            .code = fail_code,
                            .elapsed_ns = ex.elapsed_ns,
                            .log_path = if (moved_log) dst_log else ex.log,
                            .override_note = try std.fmt.allocPrint(a, "grouped allocation exited {d} before this line completed", .{ex.code}),
                            .env_map = env_map,
                        });
                    }
                    try handled.put(a, li, {});
                }
                eb.removeTree(a, batch_dir);
            }
            if (interrupted() != null) {
                try noteSkippedUnitAndAfter(a, &st, units, unit_stems, fetch_failed.items, ui, &handled, p);
                break;
            }
        }
        if (st.reservation) |r| {
            st.reservation = null;
            releaseReservation(a, r, target);
        }
        if (interrupted() != null) break;
    }

    if (try stopIfSignalled(a, &st, "build")) |c| return finishState(a, &st, c);
    if (site.admissionOn() != null and st.admission.items.len > 0 and !st.refused) {
        try st.addPhase(a, "admission", "ok", 0, null);
    }

    var build_statuses: std.ArrayList([]const u8) = .empty;
    for (st.lines.items) |l| {
        if (std.mem.eql(u8, l.phase, "build")) try build_statuses.append(a, l.status);
    }
    const bo = buildPhaseOutcome(build_statuses.items, st.refused, st.pending);
    try st.addPhase(a, "build", bo.status, null, bo.note);

    // 19. Checks phase
    const any_staged = switch (try p.anyStaged(a, lines)) {
        .ok => |v| v,
        .err => |f| {
            st.res.message = f.msg;
            return finishState(a, &st, f.code);
        },
    };
    switch (try p.checkCmd(a, any_staged)) {
        .ok => |maybe_cmd| {
            if (maybe_cmd) |cmd| {
                if (!st.failed and !st.refused and !st.pending) {
                    logPhase("INFO", "checks", target, "start");
                    const clog = try std.fs.path.join(a, &.{ log_dir, "checks.log" });
                    switch (try st.exec(a, "checks", &cmd, &env, unset_env, clog, env_map)) {
                        .ok => |ex| {
                            if (interrupted() == null) {
                                if (ex.code == 0) {
                                    try st.addPhase(a, "checks", "ok", 0, null);
                                } else {
                                    const msg = try std.fmt.allocPrint(a, "check command exited {d}", .{ex.code});
                                    logPhase("ERROR", "checks", target, msg);
                                    try st.addPhase(a, "checks", "failed", ex.code, msg);
                                    st.failed = true;
                                }
                            }
                        },
                        .err => |f| {
                            st.res.message = f.msg;
                            return finishState(a, &st, f.code);
                        },
                    }
                    if (try stopIfSignalled(a, &st, "checks")) |c| return finishState(a, &st, c);
                } else {
                    try st.addPhase(a, "checks", "skipped", null, "the build did not finish cleanly");
                }
            }
        },
        .err => |f| {
            st.res.message = f.msg;
            return finishState(a, &st, f.code);
        },
    }

    // 20. Verification phase (package-plan --verify)
    if (p.package_plan_input != null and (p.verify_package_plan or p.verify_elf)) {
        switch (try p.verificationCmds(a)) {
            .ok => |cmds| {
                if (!st.failed and !st.refused and !st.pending) {
                    var v_fail: ?struct { code: i32, msg: []const u8 } = null;
                    for (cmds, 0..) |cmd, idx| {
                        logPhase("INFO", "verification", target, try std.fmt.allocPrint(a, "{s}: start", .{cmd.name}));
                        const vlog = try std.fs.path.join(a, &.{ log_dir, try std.fmt.allocPrint(a, "verification-{d}.log", .{idx + 1}) });
                        switch (try st.exec(a, "verification", &cmd, &env, unset_env, vlog, env_map)) {
                            .ok => |ex| {
                                if (interrupted() == null) {
                                    if (ex.code == 0) {
                                        logPhase("INFO", "verification", target, try std.fmt.allocPrint(a, "{s}: ok", .{cmd.name}));
                                    } else {
                                        const msg = try std.fmt.allocPrint(a, "{s} exited {d}", .{ cmd.name, ex.code });
                                        logPhase("ERROR", "verification", target, msg);
                                        if (v_fail == null) v_fail = .{ .code = ex.code, .msg = msg };
                                    }
                                }
                            },
                            .err => |f| {
                                st.res.message = f.msg;
                                return finishState(a, &st, f.code);
                            },
                        }
                        if (try stopIfSignalled(a, &st, "verification")) |c| return finishState(a, &st, c);
                    }
                    if (v_fail) |vf| {
                        try st.addPhase(a, "verification", "failed", vf.code, vf.msg);
                        st.failed = true;
                    } else {
                        try st.addPhase(a, "verification", "ok", 0, null);
                    }
                } else {
                    try st.addPhase(a, "verification", "skipped", null, "the build did not finish cleanly");
                }
            },
            .err => |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
        }
    }

    // 21. Caches phase
    if (!st.failed and !st.refused and !st.pending) {
        switch (try p.cacheCmd(a)) {
            .ok => |maybe_cmd| {
                if (maybe_cmd) |cmd| {
                    logPhase("INFO", "caches", target, "start");
                    const clog = try std.fs.path.join(a, &.{ log_dir, "caches.log" });
                    switch (try st.exec(a, "caches", &cmd, &env, unset_env, clog, env_map)) {
                        .ok => |ex| {
                            if (interrupted() == null) {
                                if (ex.code == 0) {
                                    try st.addPhase(a, "caches", "ok", 0, null);
                                } else {
                                    const msg = try std.fmt.allocPrint(a, "cache command exited {d}", .{ex.code});
                                    logPhase("ERROR", "caches", target, msg);
                                    try st.addPhase(a, "caches", "failed", ex.code, msg);
                                    st.failed = true;
                                }
                            }
                        },
                        .err => |f| {
                            st.res.message = f.msg;
                            return finishState(a, &st, f.code);
                        },
                    }
                    if (try stopIfSignalled(a, &st, "caches")) |c| return finishState(a, &st, c);
                }
            },
            .err => |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
        }
    } else {
        switch (try p.cacheCmd(a)) {
            .ok => |maybe_cmd| {
                if (maybe_cmd != null) {
                    try st.addPhase(a, "caches", "skipped", null, "the build did not finish cleanly");
                }
            },
            .err => {},
        }
    }

    // 22. Inventory phase
    if (!st.failed and !st.refused and !st.pending) {
        switch (try p.inventoryCmd(a)) {
            .ok => |maybe_cmd| {
                if (maybe_cmd) |cmd| {
                    logPhase("INFO", "inventory", target, "start");
                    const ilog = try std.fs.path.join(a, &.{ log_dir, "inventory.log" });
                    switch (try st.exec(a, "inventory", &cmd, &env, unset_env, ilog, env_map)) {
                        .ok => |ex| {
                            if (interrupted() == null) {
                                if (ex.code == 0) {
                                    try st.addPhase(a, "inventory", "ok", 0, null);
                                } else {
                                    const msg = try std.fmt.allocPrint(a, "inventory emit exited {d}", .{ex.code});
                                    logPhase("ERROR", "inventory", target, msg);
                                    try st.addPhase(a, "inventory", "failed", ex.code, msg);
                                    st.failed = true;
                                }
                            }
                        },
                        .err => |f| {
                            st.res.message = f.msg;
                            return finishState(a, &st, f.code);
                        },
                    }
                    if (try stopIfSignalled(a, &st, "inventory")) |c| return finishState(a, &st, c);
                }
            },
            .err => |f| {
                st.res.message = f.msg;
                return finishState(a, &st, f.code);
            },
        }
    } else {
        switch (try p.inventoryCmd(a)) {
            .ok => |maybe_cmd| {
                if (maybe_cmd != null) {
                    try st.addPhase(a, "inventory", "skipped", null, "the build did not finish cleanly");
                }
            },
            .err => {},
        }
    }

    // 23. Logs rotation phase (under exclusive rotation lock)
    const rot_res = try p.rotateCmd(a, true);
    if (rot_res == .ok and rot_res.ok != null) {
        const cmd_with_timeout = rot_res.ok.?;
        const lock_path = (try p.rotateLock(a)) orelse "";
        var should_rotate = true;
        if (rotate_lock_fd) |fd| {
            rotate_lock_fd = null;
            switch (try rotateAlone(a, fd)) {
                .alone => |afd| rotate_lock_fd = afd,
                .busy => {
                    const msg = try std.fmt.allocPrint(a, "another run under {s} holds {s}, live or rotating; the rotation is left to a run that ends alone", .{ site.filesystems.log_root, lock_path });
                    logPhase("INFO", "logs", target, try std.fmt.allocPrint(a, "rotation skipped: {s}", .{msg}));
                    try st.addPhase(a, "logs", "skipped", null, msg);
                    should_rotate = false;
                },
                .err => |e| {
                    logPhase("WARN", "logs", target, try std.fmt.allocPrint(a, "cannot take {s} alone: {s}", .{ lock_path, e }));
                    try st.addPhase(a, "logs", "failed", null, e);
                    should_rotate = false;
                },
            }
        }
        if (should_rotate) {
            const bin = tools.Tool.eb_keep_logs.bin(site);
            var probe_env_b = try buildChildEnv(a, env_map, &env, &cmd_with_timeout.env, &.{});
            defer probe_env_b.deinit();
            const probe_envp = try probe_env_b.envp();
            const probe_env = zc.env.Env.fromEnvp(probe_envp);

            const why: ?[]const u8 = switch (try tools.helpLists(a, bin, probe_env, probe_envp, "--lock-timeout")) {
                .ok => |has| if (has) null else try std.fmt.allocPrint(a, "`{s} --help` does not list it, as in eb-keep-logs 0.2.1, which takes no lock of its own", .{bin}),
                .err => |e| e,
            };
            {
                if (try stopIfSignalled(a, &st, "logs")) |c| return finishState(a, &st, c);
                const note: ?[]const u8 = if (why) |w|
                    try std.fmt.allocPrint(a, "no --lock-timeout for eb-keep-logs rotate: {s}", .{w})
                else
                    null;
                const eff_cmd: Cmd = if (note) |n| blk: {
                    logPhase("INFO", "logs", target, n);
                    const r2 = try p.rotateCmd(a, false);
                    break :blk if (r2 == .ok and r2.ok != null) r2.ok.? else cmd_with_timeout;
                } else cmd_with_timeout;

                const rlog = try std.fs.path.join(a, &.{ log_dir, "rotate.log" });
                switch (try st.exec(a, "logs", &eff_cmd, &env, unset_env, rlog, env_map)) {
                    .ok => |ex| {
                        if (interrupted() == null) {
                            switch (mapRotate(ex.code)) {
                                .ok => try st.addPhase(a, "logs", "ok", 0, note),
                                .locked => {
                                    const msg = try std.fmt.allocPrint(a, "eb-keep-logs rotate exited 75: another rotate holds {s}, and this one changed nothing; the rotation is left to it", .{try p.keepLogsLock(a)});
                                    logPhase("INFO", "logs", target, try std.fmt.allocPrint(a, "rotation skipped: {s}", .{msg}));
                                    try st.addPhase(a, "logs", "skipped", ex.code, msg);
                                },
                                .failed => {
                                    const msg = try std.fmt.allocPrint(a, "eb-keep-logs rotate exited {d}", .{ex.code});
                                    logPhase("ERROR", "logs", target, msg);
                                    try st.addPhase(a, "logs", "failed", ex.code, msg);
                                    st.failed = true;
                                },
                            }
                        }
                    },
                    .err => |f| {
                        st.res.message = f.msg;
                        return finishState(a, &st, f.code);
                    },
                }
                if (try stopIfSignalled(a, &st, "logs")) |c| return finishState(a, &st, c);
            }
        }
    }

    return finishState(a, &st, null);
}

// ---------- JSON Serialization & Summary Bridge ----------

fn writeJsonFloat(out: *std.ArrayList(u8), a: Allocator, v: f64) Allocator.Error!void {
    if (v == 0.0) {
        try out.appendSlice(a, "0.0");
        return;
    }
    var buf: [64]u8 = undefined;
    const raw = std.fmt.bufPrint(&buf, "{d:.3}", .{v}) catch "0.0";
    var end = raw.len;
    while (end > 0 and raw[end - 1] == '0') end -= 1;
    if (end > 0 and raw[end - 1] == '.') {
        try out.appendSlice(a, raw[0..end]);
        try out.append(a, '0');
    } else {
        try out.appendSlice(a, raw[0..end]);
    }
}

pub fn runResultToJson(a: Allocator, res: *const RunResult) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n");
    try out.print(a, "  \"schema_version\": {d},\n", .{res.schema_version});
    try out.appendSlice(a, "  \"kind\": ");
    try eb.writeJsonString(&out, a, res.kind);
    try out.appendSlice(a, ",\n  \"site\": ");
    try eb.writeJsonString(&out, a, res.site);
    try out.appendSlice(a, ",\n  \"target\": ");
    try eb.writeJsonString(&out, a, res.target);
    try out.appendSlice(a, ",\n  \"build_type\": ");
    try eb.writeJsonString(&out, a, res.build_type);
    try out.appendSlice(a, ",\n  \"run_id\": ");
    try eb.writeJsonString(&out, a, res.run_id);
    try out.appendSlice(a, ",\n  \"list\": ");
    try eb.writeJsonString(&out, a, res.list);
    try out.appendSlice(a, ",\n  \"log_dir\": ");
    try eb.writeJsonString(&out, a, res.log_dir);
    try out.appendSlice(a, ",\n  \"started_at\": ");
    try eb.writeJsonString(&out, a, res.started_at);
    try out.appendSlice(a, ",\n  \"ended_at\": ");
    try eb.writeJsonString(&out, a, res.ended_at);
    try out.appendSlice(a, ",\n  \"duration_seconds\": ");
    try writeJsonFloat(&out, a, res.duration_seconds);
    try out.print(a, ",\n  \"exit_code\": {d}", .{res.exit_code});
    try out.print(a, ",\n  \"sharded\": {s}", .{if (res.sharded) "true" else "false"});

    if (res.input_digest) |d| {
        try out.appendSlice(a, ",\n  \"input_digest\": ");
        try eb.writeJsonString(&out, a, d);
    }
    if (res.package_plan_digest) |d| {
        try out.appendSlice(a, ",\n  \"package_plan_digest\": ");
        try eb.writeJsonString(&out, a, d);
    }
    if (res.input_attestation) |*att| {
        try out.appendSlice(a, ",\n  \"input_attestation\": ");
        try attest_mod.writeAttestationJson(&out, a, att, 1);
    }

    // counts (sorted keys)
    try out.appendSlice(a, ",\n  \"counts\": ");
    if (res.counts.count() == 0) {
        try out.appendSlice(a, "{}");
    } else {
        var keys: std.ArrayList([]const u8) = .empty;
        var it = res.counts.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        try out.appendSlice(a, "{\n");
        for (keys.items, 0..) |k, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    ");
            try eb.writeJsonString(&out, a, k);
            try out.print(a, ": {d}", .{res.counts.get(k).?});
        }
        try out.appendSlice(a, "\n  }");
    }

    // not_configured
    try out.appendSlice(a, ",\n  \"not_configured\": ");
    if (res.not_configured.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (res.not_configured, 0..) |nc, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    ");
            try eb.writeJsonString(&out, a, nc);
        }
        try out.appendSlice(a, "\n  ]");
    }

    // admission
    try out.appendSlice(a, ",\n  \"admission\": ");
    if (res.admission.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (res.admission, 0..) |ad, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"unit\": ");
            try eb.writeJsonString(&out, a, ad.unit);
            try out.print(a, ",\n      \"attempts\": {d},\n      \"outcome\": ", .{ad.attempts});
            try eb.writeJsonString(&out, a, ad.outcome);
            if (ad.last_json) |lj| {
                try out.appendSlice(a, ",\n      \"last_json\": ");
                try eb.writeJsonString(&out, a, lj);
            }
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    // phases (alphabetical field order matching serde_json::to_value)
    try out.appendSlice(a, ",\n  \"phases\": ");
    if (res.phases.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (res.phases, 0..) |ph, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n");
            if (ph.duration_seconds) |d| {
                try out.appendSlice(a, "      \"duration_seconds\": ");
                try writeJsonFloat(&out, a, d);
                try out.appendSlice(a, ",\n");
            }
            if (ph.exit_code) |ec| try out.print(a, "      \"exit_code\": {d},\n", .{ec});
            try out.appendSlice(a, "      \"name\": ");
            try eb.writeJsonString(&out, a, ph.name);
            if (ph.note) |n| {
                try out.appendSlice(a, ",\n      \"note\": ");
                try eb.writeJsonString(&out, a, n);
            }
            try out.appendSlice(a, ",\n      \"status\": ");
            try eb.writeJsonString(&out, a, ph.status);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    // lines (alphabetical field order matching serde_json::to_value)
    try out.appendSlice(a, ",\n  \"lines\": ");
    if (res.lines.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (res.lines, 0..) |lr, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n");
            if (lr.duration_seconds) |d| {
                try out.appendSlice(a, "      \"duration_seconds\": ");
                try writeJsonFloat(&out, a, d);
                try out.appendSlice(a, ",\n");
            }
            try out.appendSlice(a, "      \"easyconfig\": ");
            try eb.writeJsonString(&out, a, lr.easyconfig);
            if (lr.exit_code) |ec| try out.print(a, ",\n      \"exit_code\": {d}", .{ec});
            try out.appendSlice(a, ",\n      \"log\": ");
            try eb.writeJsonString(&out, a, lr.log);
            if (lr.note) |n| {
                try out.appendSlice(a, ",\n      \"note\": ");
                try eb.writeJsonString(&out, a, n);
            }
            if (lr.outputs.len > 0) {
                try out.appendSlice(a, ",\n      \"outputs\": [\n");
                for (lr.outputs, 0..) |op, oi| {
                    if (oi > 0) try out.appendSlice(a, ",\n");
                    try out.appendSlice(a, "        ");
                    try eb.writeJsonString(&out, a, op);
                }
                try out.appendSlice(a, "\n      ]");
            }
            try out.appendSlice(a, ",\n      \"phase\": ");
            try eb.writeJsonString(&out, a, lr.phase);
            try out.appendSlice(a, ",\n      \"status\": ");
            try eb.writeJsonString(&out, a, lr.status);
            if (lr.translated_from) |tf| try out.print(a, ",\n      \"translated_from\": {d}", .{tf});
            try out.appendSlice(a, ",\n      \"unit\": ");
            try eb.writeJsonString(&out, a, lr.unit);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    if (res.deselected.len > 0) {
        try out.appendSlice(a, ",\n  \"deselected\": [\n");
        for (res.deselected, 0..) |d, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"easyconfig\": ");
            try eb.writeJsonString(&out, a, d.easyconfig);
            try out.appendSlice(a, ",\n      \"unit\": ");
            try eb.writeJsonString(&out, a, d.unit);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    if (res.message) |m| {
        try out.appendSlice(a, ",\n  \"message\": ");
        try eb.writeJsonString(&out, a, m);
    }
    if (res.interrupted_by) |ib| {
        try out.appendSlice(a, ",\n  \"interrupted_by\": ");
        try eb.writeJsonString(&out, a, ib);
    }

    if (res.env_diff) |*d| {
        try out.appendSlice(a, ",\n  \"env_diff\": ");
        try env_diff_mod.writeJson(&out, a, d, 1);
    }

    try out.appendSlice(a, "\n}\n");
    return out.toOwnedSlice(a);
}

pub fn runDir(res: *const RunResult) []const u8 {
    return std.fs.path.dirname(res.log_dir) orelse res.log_dir;
}

pub fn toSummaryEntry(
    a: Allocator,
    res: *const RunResult,
    command: []const u8,
    result_path: ?[]const u8,
    watch_json: ?std.json.Value,
) Allocator.Error!summary_mod.TargetSummary {
    var phases: std.ArrayList(summary_mod.PhaseSummary) = .empty;
    errdefer phases.deinit(a);
    for (res.phases) |ph| {
        try phases.append(a, .{
            .name = ph.name,
            .status = ph.status,
            .exit_code = ph.exit_code,
            .duration_seconds = ph.duration_seconds,
            .reason = ph.note,
        });
    }
    for (res.not_configured) |n| {
        var present = false;
        for (phases.items) |ph| {
            if (std.mem.eql(u8, ph.name, n)) {
                present = true;
                break;
            }
        }
        if (!present) {
            try phases.append(a, .{
                .name = n,
                .status = "not configured",
            });
        }
    }
    std.mem.sort(summary_mod.PhaseSummary, phases.items, {}, struct {
        fn lt(_: void, x: summary_mod.PhaseSummary, y: summary_mod.PhaseSummary) bool {
            return phaseIndex(x.name) < phaseIndex(y.name);
        }
    }.lt);

    var packages: std.ArrayList(summary_mod.PackageSummary) = .empty;
    errdefer {
        for (packages.items) |p| if (p.module) |m| a.free(m);
        packages.deinit(a);
    }
    for (res.lines) |lr| {
        const module = try eb.moduleRel(a, lr.easyconfig);
        packages.append(a, .{
            .easyconfig = lr.easyconfig,
            .module = module,
            .unit = lr.unit,
            .phase = lr.phase,
            .status = lr.status,
            .exit_code = lr.exit_code,
            .duration_seconds = lr.duration_seconds,
            .log = lr.log,
            .reason = lr.note,
        }) catch |err| {
            if (module) |m| a.free(m);
            return err;
        };
    }

    var desel: std.ArrayList([]const u8) = .empty;
    errdefer desel.deinit(a);
    for (res.deselected) |d| try desel.append(a, d.easyconfig);

    var counts: std.ArrayList(summary_mod.CountPair) = .empty;
    errdefer counts.deinit(a);
    var cit = res.counts.iterator();
    while (cit.next()) |ent| {
        try counts.append(a, .{ .status = ent.key_ptr.*, .count = ent.value_ptr.* });
    }
    std.mem.sort(summary_mod.CountPair, counts.items, {}, struct {
        fn lt(_: void, x: summary_mod.CountPair, y: summary_mod.CountPair) bool {
            return std.mem.order(u8, x.status, y.status) == .lt;
        }
    }.lt);

    const counts_s = try counts.toOwnedSlice(a);
    errdefer a.free(counts_s);
    const phases_s = try phases.toOwnedSlice(a);
    errdefer a.free(phases_s);
    const packages_s = try packages.toOwnedSlice(a);
    errdefer {
        for (packages_s) |p| if (p.module) |m| a.free(m);
        a.free(packages_s);
    }
    const desel_s = try desel.toOwnedSlice(a);
    errdefer a.free(desel_s);

    return .{
        .name = res.target,
        .command = command,
        .build_type = res.build_type,
        .run_id = res.run_id,
        .list = res.list,
        .log_dir = res.log_dir,
        .result = result_path,
        .started_at = res.started_at,
        .ended_at = res.ended_at,
        .duration_seconds = res.duration_seconds,
        .exit_code = res.exit_code,
        .status = summary_mod.statusOf(res.exit_code),
        .message = res.message,
        .interrupted_by = res.interrupted_by,
        .counts = counts_s,
        .phases = phases_s,
        .packages = packages_s,
        .deselected = desel_s,
        .watch_json = watch_json,
    };
}

// ---------- Unit Tests ----------

test "admission wait never exceeds maximum" {
    try std.testing.expectEqual(@as(u64, 60), cappedWait(60, 600));
    try std.testing.expectEqual(@as(u64, 120), doubledWait(60, 600));
    try std.testing.expectEqual(@as(u64, 600), doubledWait(480, 600));
    try std.testing.expectEqual(@as(u64, 600), doubledWait(600, 600));
    try std.testing.expectEqual(@as(u64, 50), cappedWait(120, 50));
    try std.testing.expectEqual(@as(u64, 50), doubledWait(50, 50));
    try std.testing.expectEqual(@as(u64, 50), doubledWait(120, 50));
    try std.testing.expectEqual(@as(u64, 0), cappedWait(5, 0));
}

test "pending line makes build phase pending" {
    const out = buildPhaseOutcome(&.{"pending"}, false, true);
    try std.testing.expectEqualStrings("pending", out.status);
    try std.testing.expectEqual(@as(?[]const u8, null), out.note);
}

test "parseOomCount handles valid and invalid outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r0 = try parseOomCount(a, "node=16:32768\noom=0 total=2\n");
    try std.testing.expect(r0 == .ok and r0.ok == 0);

    const r2 = try parseOomCount(a, "oom=3 foo\n");
    try std.testing.expect(r2 == .ok and r2.ok == 3);

    const r_none = try parseOomCount(a, "no count here\n");
    try std.testing.expect(r_none == .err);

    const r_dup = try parseOomCount(a, "oom=1\noom=2\n");
    try std.testing.expect(r_dup == .err);
}

test "env_diff is written only when a run recorded it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var res: RunResult = .{
        .site = "s",
        .target = "cpu",
        .build_type = "production",
        .run_id = "r",
        .list = "l",
        .log_dir = "d",
        .started_at = "a",
        .ended_at = "b",
    };
    const plain = try runResultToJson(a, &res);
    try std.testing.expect(std.mem.indexOf(u8, plain, "env_diff") == null);
    res.env_diff = .{ .site = &.{.{ .name = "A", .before = null, .after = "1" }} };
    const with = try runResultToJson(a, &res);
    try std.testing.expect(std.mem.startsWith(u8, with, plain[0 .. plain.len - 3]));
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, with, .{})).object;
    const site = doc.get("env_diff").?.object.get("site").?.array.items;
    try std.testing.expectEqualStrings("1", site[0].object.get("after").?.string);
}

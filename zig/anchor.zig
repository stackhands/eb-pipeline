//! The admission anchor: a Slurm job held for the whole of a run, whose id
//! the run's inode reservations carry, so that `stack admit` counts them
//! while the run lives and not after.
//!
//! Port of `src/anchor.rs`. The batch script is `#!EXE anchor-hold` and the
//! kernel runs this program directly. `waitForever` is `pause(2)` in a loop:
//! the default SIGTERM/SIGINT action ends the process, which is what `scancel`
//! delivers. No shell is started.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");

const Allocator = std.mem.Allocator;
const fsx = zc.fsx;
const sys = zc.sys;

/// Asked between looks at `squeue`. A value ends the wait with that exit code.
pub const StopFn = *const fn (ctx: ?*anyopaque) ?i32;

pub const Fail = struct {
    code: i32,
    msg: []u8,

    pub fn deinit(self: *Fail, gpa: Allocator) void {
        gpa.free(self.msg);
        self.msg = &.{};
    }
};

pub const ScriptResult = union(enum) {
    ok: []u8,
    err: []u8,
};

pub const HoldResult = union(enum) {
    ok: Anchor,
    err: Fail,
};

/// The Slurm programs the anchor runs, by absolute path.
pub const Slurm = struct {
    sbatch: []const u8,
    squeue: []const u8,
    scancel: []const u8,
};

/// A held anchor job. `cancel` is what Rust's `Drop` does: `scancel` the id.
pub const Anchor = struct {
    id: []u8,
    scancel: []u8,
    gpa: Allocator,

    pub fn jobId(self: *const Anchor) []const u8 {
        return self.id;
    }

    pub fn cancel(self: *Anchor, envp: zc.proc.Envp) void {
        if (self.id.len == 0) return;
        const id = self.id;
        const bin = self.scancel;
        self.id = &.{};
        self.scancel = &.{};
        defer self.gpa.free(id);
        defer self.gpa.free(bin);
        if (bin.len == 0) return;
        const argv = [_][]const u8{ bin, id };
        const exe = resolveOrSame(self.gpa, bin, envp) orelse return;
        defer if (exe.owned) |p| self.gpa.free(p);
        const devnull = sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch return;
        defer sys.close(devnull);
        const ran = zc.proc.run(self.gpa, exe.path, &argv, envp, .{
            .stdin = null,
            .stdout_fd = devnull,
            .stderr_fd = devnull,
            .timeout_ms = null,
            .new_session = true,
            .exec_error = true,
        }) catch return;
        ran.deinit(self.gpa);
    }
};

const Resolved = struct {
    path: []const u8,
    owned: ?[]u8,
};

fn resolveOrSame(gpa: Allocator, exe: []const u8, envp: zc.proc.Envp) ?Resolved {
    if (exe.len > 0 and exe[0] == '/') return .{ .path = exe, .owned = null };
    const env = zc.env.Env.fromEnvp(envp);
    const found = zc.proc.resolveExecutable(gpa, exe, env.get("PATH")) catch return null;
    return if (found) |p| .{ .path = p, .owned = p } else null;
}

fn exeRejected(exe: []const u8) bool {
    if (exe.len == 0 or exe[0] != '/') return true;
    for (exe) |b| {
        if (b == ' ' or b == '\t' or b == '\n' or b == '\r' or b == 0x0c or b == 0) return true;
    }
    return false;
}

/// The batch script of the anchor job. `exe` must be one absolute interpreter
/// word: Linux reads at most 255 bytes of a `#!` line.
pub fn script(gpa: Allocator, exe: []const u8) Allocator.Error!ScriptResult {
    if (exeRejected(exe)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: the anchor's batch script runs this program, whose path must be absolute and hold no white space", .{exe}) };
    }
    const line = try std.fmt.allocPrint(gpa, "#!{s} anchor-hold\n", .{exe});
    if (line.len > 255) {
        const err = try std.fmt.allocPrint(gpa, "{s}: too long for the `#!` line of a batch script", .{exe});
        gpa.free(line);
        return .{ .err = err };
    }
    return .{ .ok = line };
}

/// The job id of `sbatch --parsable` output: `ID` or `ID;CLUSTER`.
/// The slice is borrowed from `out` (after Unicode trim).
pub fn parsableId(out: []const u8) ?[]const u8 {
    const trimmed = list_mod.trimUnicode(out);
    const id_end = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len;
    const id = list_mod.trimUnicode(trimmed[0..id_end]);
    if (id.len == 0 or id[0] == '0') return null;
    for (id) |b| if (!std.ascii.isDigit(b)) return null;
    return id;
}

fn refused(gpa: Allocator, inner: []u8) Allocator.Error!Fail {
    errdefer gpa.free(inner);
    const msg = try std.fmt.allocPrint(gpa, "admission anchor: {s}", .{inner});
    gpa.free(inner);
    return .{ .code = eb.Exit.refused, .msg = msg };
}

fn osText(gpa: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (sys.asError(err)) |se| return eb.formatOsError(gpa, se);
    return switch (err) {
        error.NotAbsolute => gpa.dupe(u8, "Not a directory (os error 20)"),
        error.TimedOut => gpa.dupe(u8, "timed out"),
        error.StreamTooLong => gpa.dupe(u8, "output exceeded the capture limit"),
        else => std.fmt.allocPrint(gpa, "{s}", .{@errorName(err)}),
    };
}

const Captured = struct {
    term: zc.proc.Term,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: Captured, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runExe(
    gpa: Allocator,
    exe: []const u8,
    argv: []const []const u8,
    envp: zc.proc.Envp,
    opts: zc.proc.Options,
) (Allocator.Error)!union(enum) { ok: Captured, err: []u8 } {
    const resolved = resolveOrSame(gpa, exe, envp) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: No such file or directory (os error 2)", .{exe}) };
    };
    defer if (resolved.owned) |p| gpa.free(p);
    const ran = zc.proc.run(gpa, resolved.path, argv, envp, opts) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const detail = try osText(gpa, e);
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ exe, detail }) };
    };
    return .{ .ok = .{ .term = ran.term, .stdout = ran.stdout, .stderr = ran.stderr } };
}

fn sleepSecs(secs: u64) void {
    if (secs == 0) return;
    var ts = linux.timespec{
        .sec = @intCast(@min(secs, std.math.maxInt(i64))),
        .nsec = 0,
    };
    while (true) {
        var rem = linux.timespec{ .sec = 0, .nsec = 0 };
        if (linux.errno(linux.nanosleep(&ts, &rem)) != .INTR) return;
        if (rem.sec <= 0 and rem.nsec <= 0) return;
        ts = rem;
    }
}

fn queryState(gpa: Allocator, squeue: []const u8, id: []const u8, envp: zc.proc.Envp) Allocator.Error![]u8 {
    const argv = [_][]const u8{ squeue, "-h", "-j", id, "-o", "%T" };
    const ran = runExe(gpa, squeue, &argv, envp, .{
        .stdin = null,
        .stderr_limit = 0,
        .stdout_limit = 1 << 20,
        .timeout_ms = null,
        .new_session = true,
        .exec_error = true,
    }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return gpa.dupe(u8, "");
    };
    switch (ran) {
        .err => |e| {
            gpa.free(e);
            return gpa.dupe(u8, "");
        },
        .ok => |cap| {
            defer cap.deinit(gpa);
            const state = list_mod.trimUnicode(cap.stdout);
            return gpa.dupe(u8, state);
        },
    }
}

fn anchorFlag(arg: []const u8) enum { no, bare, value } {
    if (arg.len < 2 or arg[0] != '-') return .no;
    const banned = [_][]const u8{
        "--wrap", "--export", "--uid", "--gid", "--chdir", "--output", "--error", "--job-name", "--parsable", "--input",
    };
    for (banned) |b| {
        if (std.mem.eql(u8, arg, b) or (std.mem.startsWith(u8, arg, b) and arg.len > b.len and arg[b.len] == '=')) return .no;
    }
    const shorts = [_][]const u8{ "-o", "-e", "-J", "-D", "-W", "-i" };
    for (shorts) |s| if (std.mem.eql(u8, arg, s) or std.mem.startsWith(u8, arg, s)) return .no;
    const allow = [_][]const u8{ "--account", "--partition", "--qos", "--time", "--reservation", "--comment", "--clusters" };
    for (allow) |a| {
        if (std.mem.eql(u8, arg, a)) return .value;
        if (std.mem.startsWith(u8, arg, a) and arg.len > a.len and arg[a.len] == '=') return .bare;
    }
    const allow_short = [_][]const u8{ "-A", "-p", "-q", "-t", "-M" };
    for (allow_short) |s| if (std.mem.eql(u8, arg, s)) return .value;
    return .no;
}

fn anchorArgsOk(args: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        switch (anchorFlag(args[i])) {
            .no => return false,
            .bare => {},
            .value => {
                if (i + 1 >= args.len) return false;
                i += 1;
                if (args[i].len == 0 or args[i][0] == '-') return false;
            },
        }
    }
    return true;
}

/// Submit the anchor and wait until it is `RUNNING`, at most `wait_secs`,
/// looking every `poll_secs`. 78 when it cannot be submitted, ends before it
/// runs, or does not start in time. `stop` is asked between looks.
pub fn hold(
    gpa: Allocator,
    slurm: Slurm,
    exe: []const u8,
    args: []const []const u8,
    name: []const u8,
    wait_secs: u64,
    poll_secs: u64,
    stop: ?StopFn,
    stop_ctx: ?*anyopaque,
    envp: zc.proc.Envp,
) (Allocator.Error)!HoldResult {
    const body = switch (try script(gpa, exe)) {
        .ok => |s| s,
        .err => |e| return .{ .err = try refused(gpa, e) },
    };
    defer gpa.free(body);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, slurm.sbatch);
    try argv.append(gpa, "--parsable");
    if (!anchorArgsOk(args)) {
        return .{ .err = try refused(gpa, try gpa.dupe(u8, "anchor arguments are not an allow-listed sbatch option")) };
    }
    try argv.appendSlice(gpa, args);
    const job_name = try std.fmt.allocPrint(gpa, "--job-name={s}", .{name});
    defer gpa.free(job_name);
    try argv.append(gpa, job_name);
    try argv.append(gpa, "--output=/dev/null");

    const submitted = try runExe(gpa, slurm.sbatch, argv.items, envp, .{
        .stdin = body,
        .stderr_fd = 2,
        .stdout_limit = 1 << 20,
        .timeout_ms = null,
        .new_session = true,
        .exec_error = true,
    });
    const cap = switch (submitted) {
        .err => |e| return .{ .err = try refused(gpa, e) },
        .ok => |c| c,
    };
    defer cap.deinit(gpa);
    switch (cap.term) {
        .exited => |code| if (code != 0) {
            return .{ .err = try refused(gpa, try gpa.dupe(u8, "sbatch did not submit the job")) };
        },
        .signaled => return .{ .err = try refused(gpa, try gpa.dupe(u8, "sbatch did not submit the job")) },
    }
    const id_src = parsableId(cap.stdout) orelse {
        return .{ .err = try refused(gpa, try gpa.dupe(u8, "sbatch printed no job id")) };
    };
    eb.logPrint("INFO [admission] {s}: anchor job {s} submitted; waiting for the reservation holder, not a build worker", .{ name, id_src });
    var anchor = Anchor{
        .id = try gpa.dupe(u8, id_src),
        .scancel = try gpa.dupe(u8, slurm.scancel),
        .gpa = gpa,
    };
    var live = true;
    defer if (live) anchor.cancel(envp);

    var waited: u64 = 0;
    while (true) {
        const state = try queryState(gpa, slurm.squeue, anchor.id, envp);
        defer gpa.free(state);
        if (std.mem.eql(u8, state, "RUNNING")) {
            live = false;
            return .{ .ok = anchor };
        }
        if (!std.mem.eql(u8, state, "PENDING") and !std.mem.eql(u8, state, "CONFIGURING")) {
            const shown = if (state.len == 0) "gone" else state;
            const inner = try std.fmt.allocPrint(gpa, "job {s} is {s}, not running", .{ anchor.id, shown });
            return .{ .err = try refused(gpa, inner) };
        }
        if (waited >= wait_secs) {
            const inner = try std.fmt.allocPrint(gpa, "job {s} did not start within {d} seconds", .{ anchor.id, wait_secs });
            return .{ .err = try refused(gpa, inner) };
        }
        if (stop) |fn_stop| if (fn_stop(stop_ctx)) |code| {
            return .{ .err = .{
                .code = code,
                .msg = try gpa.dupe(u8, "interrupted while waiting for the admission anchor"),
            } };
        };
        sleepSecs(poll_secs);
        waited +|= poll_secs;
    }
}

/// The body of `anchor-hold`: wait until a signal ends the process.
/// SIGTERM and SIGINT keep their default terminate action, so `scancel`
/// (which signals the job) ends this process. A caught signal only wakes
/// `pause`; the loop waits again.
pub fn waitForever() noreturn {
    while (true) {
        _ = linux.pause();
    }
}

test "the script names this program on its interpreter line" {
    const gpa = std.testing.allocator;
    const ok = switch (try script(gpa, "/opt/bin/eb-pipeline")) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("#!/opt/bin/eb-pipeline anchor-hold\n", ok);

    for ([_][]const u8{
        "eb-pipeline",
        "/opt/my tools/eb-pipeline",
    }) |bad| {
        switch (try script(gpa, bad)) {
            .ok => |s| {
                gpa.free(s);
                return error.TestUnexpectedResult;
            },
            .err => |e| gpa.free(e),
        }
    }
    const long = try gpa.alloc(u8, 261);
    defer gpa.free(long);
    long[0] = '/';
    @memset(long[1..], 'x');
    switch (try script(gpa, long)) {
        .ok => |s| {
            gpa.free(s);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "too long") != null);
        },
    }
}

test "the job id of parsable output" {
    try std.testing.expectEqualStrings("123", parsableId("123\n").?);
    try std.testing.expectEqualStrings("456", parsableId("456;example\n").?);
    try std.testing.expect(parsableId("") == null);
    try std.testing.expect(parsableId("012") == null);
    try std.testing.expect(parsableId("Submitted batch job 7") == null);
}

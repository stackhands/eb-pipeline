//! The controller is never queried, and job names are not a worker identity.
//! The parent copies only a status line from the build log to the console.
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const marker = "eb-pipeline: worker started job=";
const waiting = "srun: job ";
const reason = " queued and waiting for resources";
/// A queued allocation is repeated on the console at this interval, from the
/// monotonic clock alone: the controller is never asked.
const remind_every: u128 = 15 * std.time.ns_per_min;

fn jobId(s: []const u8) bool {
    if (s.len == 0 or s.len > 20 or s[0] == '0') return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn stepId(s: []const u8) bool {
    return std.mem.eql(u8, s, "0") or jobId(s) or std.mem.eql(u8, s, "batch") or
        std.mem.eql(u8, s, "extern") or std.mem.eql(u8, s, "interactive") or std.mem.eql(u8, s, "-");
}

/// The live runner adds this handshake only for a Slurm launch.
pub fn wraps(argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    for (argv[0 .. argv.len - 1], argv[1..]) |sub, delimiter| {
        if (std.mem.eql(u8, sub, "__worker-status") and std.mem.eql(u8, delimiter, "--")) return true;
    }
    return false;
}

pub fn announce(a: std.mem.Allocator, env: zc.env.Env) void {
    if (env.get("SLURM_PROCID")) |rank| if (!std.mem.eql(u8, rank, "0")) return;
    const job = env.get("SLURM_JOB_ID") orelse return;
    if (!jobId(job)) return;
    const raw_step = env.get("SLURM_STEP_ID") orelse "-";
    const step = if (stepId(raw_step)) raw_step else "-";
    const line = std.fmt.allocPrint(a, marker ++ "{s} step={s}\n", .{ job, step }) catch return;
    defer a.free(line);
    zc.sys.writeAll(2, line) catch {};
}

const Event = union(enum) {
    queued: []const u8,
    started: struct { job: []const u8, step: []const u8 },
};

fn parse(raw: []const u8) ?Event {
    // srun --label can prefix rank-zero worker lines.
    const line = if (std.mem.startsWith(u8, raw, "0: ")) raw[3..] else raw;
    if (std.mem.startsWith(u8, line, marker)) {
        const fields = line[marker.len..];
        const sep = " step=";
        const at = std.mem.indexOf(u8, fields, sep) orelse return null;
        const job = fields[0..at];
        const step = fields[at + sep.len ..];
        if (jobId(job) and stepId(step)) return .{ .started = .{ .job = job, .step = step } };
    } else if (line.len > waiting.len + reason.len and std.mem.startsWith(u8, line, waiting) and std.mem.endsWith(u8, line, reason)) {
        const job = line[waiting.len .. line.len - reason.len];
        if (jobId(job)) return .{ .queued = job };
    }
    return null;
}

pub const Watch = struct {
    fd: zc.sys.fd_t,
    command: []const u8,
    path: []const u8,
    next_check: u128 = 0,
    bytes_seen: usize = 0,
    queued_seen: bool = false,
    started_seen: bool = false,
    queued_job: [20]u8 = undefined,
    queued_len: usize = 0,
    queued_at: u128 = 0,
    next_reminder: u128 = 0,

    fn reminderDue(self: *Watch, now: u128) ?u64 {
        if (!self.queued_seen or self.started_seen or now < self.next_reminder) return null;
        self.next_reminder = now +| remind_every;
        return @intCast((now -| self.queued_at) / std.time.ns_per_min);
    }

    pub fn poll(self: *Watch, force: bool) void {
        if (self.started_seen) return;
        const now = eb.monoNanos();
        if (!force and now < self.next_check) return;
        self.next_check = now +| std.time.ns_per_s;
        defer if (self.reminderDue(now)) |minutes| {
            const job = self.queued_job[0..self.queued_len];
            eb.logPrint("INFO [worker] {s}: Slurm job {s} still queued after {d} min, no worker started; reason: squeue --jobs={s} --format=%r; log: {s}", .{
                self.command, job, minutes, job, self.path,
            });
        };
        // Landmarks occur before worker output. Bound the read; never copy
        // general build output (which may contain credentials) to the console.
        var buf: [64 * 1024]u8 = undefined;
        const n = linux.pread(self.fd, &buf, buf.len, 0);
        if (linux.errno(n) != .SUCCESS or n <= self.bytes_seen) return;
        self.bytes_seen = n;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..n], start, '\n')) |end| {
            const line = std.mem.trimEnd(u8, buf[start..end], "\r");
            start = end + 1;
            if (parse(line)) |event| switch (event) {
                .queued => |job| if (!self.queued_seen) {
                    self.queued_seen = true;
                    @memcpy(self.queued_job[0..job.len], job);
                    self.queued_len = job.len;
                    self.queued_at = now;
                    self.next_reminder = now +| remind_every;
                    eb.logPrint("INFO [worker] {s}: Slurm job {s} queued for resources; log: {s}", .{ self.command, job, self.path });
                },
                .started => |worker| {
                    self.started_seen = true;
                    eb.logPrint("INFO [worker] {s}: started in Slurm job {s}, step {s}; combined stdout/stderr: {s}", .{
                        self.command, worker.job, worker.step, self.path,
                    });
                    break;
                },
            };
        }
    }
};

test "recognize only explicit scheduler and validated worker identities" {
    const t = std.testing;
    const queued = "srun: job 104 queued and waiting for resources";
    try t.expectEqual(@as(usize, 46), queued.len);
    try t.expectEqualStrings("104", parse(queued).?.queued);
    const worker = parse(marker ++ "104 step=0").?.started;
    try t.expectEqualStrings("104", worker.job);
    try t.expectEqualStrings("0", worker.step);
    try t.expectEqualStrings("104", parse("0: " ++ marker ++ "104 step=0").?.started.job);
    try t.expect(parse(marker ++ "104 step=0 extra") == null);
    try t.expect(parse("srun: job 0104 queued and waiting for resources") == null);
    try t.expectEqual(@as(usize, 10), waiting.len);
    try t.expectEqual(@as(usize, 33), reason.len);
    try t.expectEqual(@as(usize, 43), waiting.len + reason.len);
    const no_job = "srun: job queued and waiting for resources";
    try t.expectEqual(@as(usize, 42), no_job.len);
    try t.expectEqual(@as(usize, 9), no_job.len - reason.len);
    try t.expect(waiting.len > no_job.len - reason.len);
    try t.expect(parse(no_job) == null);
    const empty_job = waiting ++ reason;
    try t.expectEqual(@as(usize, 43), empty_job.len);
    try t.expect(parse(empty_job) == null);
    const one = "srun: job 1 queued and waiting for resources";
    try t.expectEqual(@as(usize, 44), one.len);
    try t.expectEqualStrings("1", parse(one).?.queued);
    const zero = "srun: job 0 queued and waiting for resources";
    try t.expectEqual(@as(usize, 44), zero.len);
    try t.expect(parse(zero) == null);
    try t.expect(parse(waiting ++ "x" ++ reason) == null);
    const ones20 = "11111111111111111111";
    try t.expectEqualStrings(ones20, parse(waiting ++ ones20 ++ reason).?.queued);
    try t.expect(parse(waiting ++ ones20 ++ "1" ++ reason) == null);
    try t.expect(parse("anchor job 104 holds the inode reservations of this run") == null);
}

test "a queued allocation is repeated at the interval until a worker starts" {
    const t = std.testing;
    var w = Watch{ .fd = -1, .command = "build:x", .path = "x.log" };
    try t.expect(w.reminderDue(remind_every * 4) == null);
    w.queued_seen = true;
    w.queued_at = 1;
    w.next_reminder = 1 + remind_every;
    try t.expect(w.reminderDue(remind_every) == null);
    try t.expectEqual(@as(?u64, 15), w.reminderDue(1 + remind_every));
    try t.expectEqual(@as(u128, 1 + 2 * remind_every), w.next_reminder);
    try t.expect(w.reminderDue(2 + remind_every) == null);
    try t.expectEqual(@as(u128, 1 + 2 * remind_every), w.next_reminder);
    try t.expectEqual(@as(?u64, 30), w.reminderDue(1 + 2 * remind_every));
    try t.expectEqual(@as(u128, 1 + 3 * remind_every), w.next_reminder);
    var late = Watch{ .fd = -1, .command = "build:x", .path = "x.log", .queued_seen = true, .queued_at = 1, .next_reminder = 1 + remind_every };
    try t.expectEqual(@as(?u64, 15), late.reminderDue(2 + remind_every));
    try t.expectEqual(@as(u128, 2 + 2 * remind_every), late.next_reminder);
    w.started_seen = true;
    try t.expect(w.reminderDue(1 + 9 * remind_every) == null);
}

test "only a command carrying the handshake counts as a Slurm worker launch" {
    const t = std.testing;
    try t.expect(wraps(&.{ "srun", "eb-pipeline", "__worker-status", "--", "eb" }));
    try t.expect(!wraps(&.{ "eb", "Foo-1.0.eb" }));
    try t.expect(!wraps(&.{ "eb", "__worker-status" }));
    try t.expect(!wraps(&.{}));
}

test "a started worker is seen before a due reminder" {
    const t = std.testing;
    const rc = linux.memfd_create("worker-status", 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: zc.sys.fd_t = @intCast(rc);
    defer zc.sys.close(fd);
    const line = marker ++ "104 step=0\n";
    const wrote = linux.write(fd, line.ptr, line.len);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(wrote));
    try t.expectEqual(line.len, wrote);
    var w = Watch{
        .fd = fd,
        .command = "build:x",
        .path = "w.log",
        .queued_seen = true,
        .queued_len = 3,
        .queued_at = 1,
        .next_reminder = 1,
    };
    @memcpy(w.queued_job[0..3], "104");
    w.poll(true);
    try t.expect(w.started_seen);
    try t.expectEqual(@as(u128, 1), w.next_reminder);
}

test "a due reminder still fires when the start line is past the first 64 KiB" {
    const t = std.testing;
    const rc = linux.memfd_create("worker-status-bound", 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: zc.sys.fd_t = @intCast(rc);
    defer zc.sys.close(fd);
    var prefix: [64 * 1024]u8 = undefined;
    @memset(&prefix, 'x');
    const wrote = linux.write(fd, &prefix, prefix.len);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(wrote));
    try t.expectEqual(prefix.len, wrote);
    const line = marker ++ "104 step=0\n";
    const rest = linux.write(fd, line.ptr, line.len);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(rest));
    try t.expectEqual(line.len, rest);
    var w = Watch{
        .fd = fd,
        .command = "build:x",
        .path = "w.log",
        .queued_seen = true,
        .queued_len = 3,
        .queued_at = 1,
        .next_reminder = 1,
    };
    @memcpy(w.queued_job[0..3], "104");
    w.poll(true);
    try t.expect(!w.started_seen);
    try t.expectEqual(@as(usize, 64 * 1024), w.bytes_seen);
    try t.expect(w.next_reminder > 1);
}

test "a queued line without a job id leaves the scan on the start line" {
    const t = std.testing;
    const rc = linux.memfd_create("worker-status-queued", 0);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: zc.sys.fd_t = @intCast(rc);
    defer zc.sys.close(fd);
    const line = "srun: job queued and waiting for resources\n" ++ marker ++ "104 step=0\n";
    const wrote = linux.write(fd, line.ptr, line.len);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(wrote));
    try t.expectEqual(line.len, wrote);
    var w = Watch{ .fd = fd, .command = "build:x", .path = "w.log" };
    w.poll(true);
    try t.expect(w.started_seen);
    try t.expect(!w.queued_seen);
}

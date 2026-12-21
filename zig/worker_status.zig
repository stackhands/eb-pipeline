//! Report actual Slurm allocations/steps without guessing from job names or
//! polling the controller. The worker writes its identity into the same stream
//! as the build; the parent relays just status lines to the console.
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const marker = "eb-pipeline: worker started job=";
const waiting = "srun: job ";
const reason = " queued and waiting for resources";

fn jobId(s: []const u8) bool {
    if (s.len == 0 or s.len > 20 or s[0] == '0') return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn stepId(s: []const u8) bool {
    return std.mem.eql(u8, s, "0") or jobId(s) or std.mem.eql(u8, s, "batch") or
        std.mem.eql(u8, s, "extern") or std.mem.eql(u8, s, "interactive") or std.mem.eql(u8, s, "-");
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
    } else if (std.mem.startsWith(u8, line, waiting) and std.mem.endsWith(u8, line, reason)) {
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

    pub fn poll(self: *Watch, force: bool) void {
        if (self.started_seen) return;
        const now = eb.monoNanos();
        if (!force and now < self.next_check) return;
        self.next_check = now +| std.time.ns_per_s;
        // Landmarks occur before worker output. Bound the read; never copy
        // general build output (which may contain credentials) to Jenkins.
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
    try t.expectEqualStrings("104", parse("srun: job 104 queued and waiting for resources").?.queued);
    const worker = parse(marker ++ "104 step=0").?.started;
    try t.expectEqualStrings("104", worker.job);
    try t.expectEqualStrings("0", worker.step);
    try t.expectEqualStrings("104", parse("0: " ++ marker ++ "104 step=0").?.started.job);
    try t.expect(parse(marker ++ "104 step=0 extra") == null);
    try t.expect(parse("srun: job 0104 queued and waiting for resources") == null);
    try t.expect(parse("anchor job 104 holds the inode reservations of this run") == null);
}

//! How much memory the builds of this process may use.
//!
//! A scheduler states its allocation in variables that depend on the option
//! used, and a container states none. The kernel enforces a limit in every
//! case, `memory.max` of the cgroup or of a group above it.

const std = @import("std");
const eb = @import("eb_common");

const Allocator = std.mem.Allocator;

/// The smallest limit in MiB that applies to this process: `stated`, which the
/// scheduler gave, each limit of the kernel, and the memory of the machine.
/// Null only when none of them is known.
pub fn smallest(a: Allocator, stated: ?u64) ?u64 {
    var least = lower(null, stated);
    if (eb.readTextFile(a, "/proc/self/cgroup", 64 << 10)) |text| {
        least = lower(least, cgroup(a, "/sys/fs/cgroup", text));
    } else |_| {}
    if (eb.readTextFile(a, "/proc/meminfo", 1 << 20)) |text| {
        least = lower(least, machine(text));
    } else |_| {}
    return least;
}

/// The lower of two limits. 0 is no limit.
fn lower(known: ?u64, next: ?u64) ?u64 {
    const n = next orelse return known;
    if (n == 0) return known;
    return @min(known orelse n, n);
}

/// The smallest `memory.max` in MiB from the group of this process up to
/// `root`. `membership` is the text of `/proc/self/cgroup`.
fn cgroup(a: Allocator, root: []const u8, membership: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, membership, '\n');
    const group = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::/")) break line["0::".len..];
    } else return null;
    // A process outside the root of its cgroup namespace sees `/..`.
    if (std.mem.indexOf(u8, group, "/..") != null) return null;
    var least: ?u64 = null;
    var end = group.len;
    while (true) {
        const path = std.fmt.allocPrint(a, "{s}{s}/memory.max", .{ root, group[0..end] }) catch return least;
        if (eb.readTextFile(a, path, 64)) |text| {
            if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10)) |bytes| {
                least = lower(least, @max(bytes >> 20, 1));
            } else |_| {}
        } else |_| {}
        end = std.mem.lastIndexOfScalar(u8, group[0..end], '/') orelse return least;
    }
}

/// `MemTotal` in MiB from the text of `/proc/meminfo`.
fn machine(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        var words = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \t");
        const kib = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return @max(kib / 1024, 1);
    }
    return null;
}

test "the lower limit wins and 0 is none" {
    try std.testing.expectEqual(@as(?u64, null), lower(null, null));
    try std.testing.expectEqual(@as(?u64, null), lower(null, 0));
    try std.testing.expectEqual(@as(?u64, 5), lower(null, 5));
    try std.testing.expectEqual(@as(?u64, 5), lower(5, 0));
    try std.testing.expectEqual(@as(?u64, 5), lower(5, null));
    try std.testing.expectEqual(@as(?u64, 5), lower(5, 9));
    try std.testing.expectEqual(@as(?u64, 5), lower(9, 5));
}

test "the tightest group above the process counts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/eb-pipeline-cgroup-{d}-{d}", .{ std.os.linux.getpid(), eb.monoNanos() });
    defer eb.removeTree(a, root);
    const native = @import("native_exec.zig");
    try native.mkdirAllNative(a, try std.fmt.allocPrint(a, "{s}/slurm/job_7/step_0", .{root}));
    for ([_][2][]const u8{
        .{ "slurm/job_7/step_0", "max\n" },
        .{ "slurm/job_7", "1073741824\n" },
        .{ "slurm", "4294967296\n" },
    }) |entry| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}/memory.max", .{ root, entry[0] });
        try std.testing.expect((try eb.writeAtomic(a, path, entry[1])) == null);
    }
    try std.testing.expectEqual(@as(?u64, 1024), cgroup(a, root, "0::/slurm/job_7/step_0\n"));
    try std.testing.expectEqual(@as(?u64, 1024), cgroup(a, root, "1:name=systemd:/x\n0::/slurm/job_7\n"));
    try std.testing.expectEqual(@as(?u64, 4096), cgroup(a, root, "0::/slurm\n"));
    try std.testing.expectEqual(@as(?u64, null), cgroup(a, root, "0::/\n"));
    try std.testing.expectEqual(@as(?u64, null), cgroup(a, root, "0::/../slurm\n"));
    try std.testing.expectEqual(@as(?u64, null), cgroup(a, root, "4:memory:/slurm\n"));
}

test "the machine states its memory in KiB" {
    try std.testing.expectEqual(@as(?u64, 192038), machine("MemTotal:       196647064 kB\nMemFree: 1 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), machine("MemFree: 1 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), machine("MemTotal:\n"));
}

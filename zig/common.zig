//! Shared Linux/CLI primitives for the Zig `eb-pipeline` binaries, built on
//! `zig-common` while matching the exact CLI contracts verified by
//! `tests/*.rs`.
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
pub const sys = zc.sys;
pub const fsx = zc.fsx;
pub const atomic = zc.atomic;
pub const proc = zc.proc;
pub const cli = zc.cli;
pub const env = zc.env;
pub const time = zc.time;
pub const json = zc.json;

const Allocator = std.mem.Allocator;

/// Exit code for refused invocations / usage errors (matches `exit::USAGE`).
pub const usage_exit: u8 = 2;

/// Print one line on stderr, ignoring closed or full pipe errors.
pub fn logLine(line: []const u8) void {
    cli.put(2, line);
    cli.put(2, "\n");
}

/// Formatted `logLine` to stderr.
pub fn logPrint(comptime fmt: []const u8, args: anytype) void {
    cli.print(2, fmt ++ "\n", args);
}

/// Format a `sys.Error` in Rust's `std::io::Error` style (`"<strerror> (os error N)"`),
/// or `"not a regular file"` for `error.NotRegularFile`.
pub fn formatOsError(gpa: Allocator, err: sys.Error) ![]u8 {
    if (err == error.NotRegularFile) {
        return gpa.dupe(u8, "not a regular file");
    }
    var e = sys.last_errno;
    if (e == .SUCCESS) {
        e = switch (err) {
            error.NotFound => .NOENT,
            error.Exists => .EXIST,
            error.AccessDenied => .ACCES,
            error.SymLink => .LOOP,
            error.NotDir => .NOTDIR,
            error.IsDir => .ISDIR,
            error.NotEmpty => .NOTEMPTY,
            error.NoSpace => .NOSPC,
            error.Busy => .BUSY,
            error.CrossDevice => .XDEV,
            error.InvalidArgument => .INVAL,
            error.NameTooLong => .NAMETOOLONG,
            error.TooManyLinks => .MLINK,
            error.ReadOnly => .ROFS,
            error.Unsupported => .OPNOTSUPP,
            error.NoData => .NODATA,
            error.Range => .RANGE,
            error.NoChild => .CHILD,
            error.NoProcess => .SRCH,
            error.NotRegularFile => unreachable,
            error.Unexpected => .IO,
        };
    }
    return formatErrno(gpa, e);
}

/// Format a raw Linux errno as `"<strerror> (os error N)"`.
pub fn formatErrno(gpa: Allocator, e: linux.E) ![]u8 {
    const code: u32 = @intFromEnum(e);
    if (sys.errnoText(e)) |text| {
        return std.fmt.allocPrint(gpa, "{s} (os error {d})", .{ text, code });
    }
    return std.fmt.allocPrint(gpa, "os error {d}", .{code});
}

/// Write all bytes to standard output (`fd 1`), treating a closed pipe
/// (`EPIPE`) as successful completion and formatting any other write error as
/// `"cannot write stdout: <os error>"`.
pub fn writeStdoutChecked(gpa: Allocator, bytes: []const u8) !?[]u8 {
    const saved = sys.ignorePipeSignal();
    defer saved.restore();
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(1, bytes[off..].ptr, bytes.len - off);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => {
                if (rc == 0) {
                    return try std.fmt.allocPrint(gpa, "cannot write stdout: write zero", .{});
                }
                off += rc;
            },
            .INTR => continue,
            .PIPE => return null,
            else => {
                const msg = try formatErrno(gpa, e);
                defer gpa.free(msg);
                return try std.fmt.allocPrint(gpa, "cannot write stdout: {s}", .{msg});
            },
        }
    }
    return null;
}

/// Open a regular input file without blocking on a FIFO or special file,
/// following symlinks (matches `util::open_regular_file`).
pub fn openRegularFile(path: []const u8) sys.Error!sys.fd_t {
    sys.last_errno = .SUCCESS;
    const opened = try fsx.openRegular(fsx.cwd, path, true);
    return opened.fd;
}

/// Read an entire regular file as UTF-8 bytes without blocking on non-regular files.
pub fn readTextFile(gpa: Allocator, path: []const u8, limit: usize) (sys.Error || Allocator.Error || error{ StreamTooLong, InvalidUtf8 })![]u8 {
    const fd = try openRegularFile(path);
    defer sys.close(fd);
    const bytes = try fsx.readAll(gpa, fd, limit);
    errdefer gpa.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

/// Atomically replace `path` with `bytes`.
///
/// - Refuses symlinks (`"output path is a symbolic link"`).
/// - Preserves mode, owner, and ACLs via `zig_common.atomic.atomicWrite` when
///   `path` is an existing regular file or does not yet exist.
/// - For an existing non-regular entry (such as a FIFO), atomically renames a
///   sibling temporary file over `path` without blocking on `open` (and fails
///   with `EISDIR` when `path` is a directory).
pub fn writeAtomic(gpa: Allocator, path: []const u8, bytes: []const u8) !?[]u8 {
    if (fsx.statAt(fsx.cwd, path, false)) |st| {
        if (st.isLink()) {
            return try gpa.dupe(u8, "output path is a symbolic link");
        }
        if (st.isDir()) {
            return try formatErrno(gpa, .ISDIR);
        }
        if (!st.isReg()) {
            return try replaceNonRegularAtomic(gpa, path, bytes);
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => return try formatOsError(gpa, err),
    }

    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    atomic.atomicWrite(gpa, path, bytes, .{}, &why) catch |err| {
        if (why.msg.len > 0) return try gpa.dupe(u8, why.msg);
        return try gpa.dupe(u8, atomic.describe(err));
    };
    return null;
}

fn replaceNonRegularAtomic(gpa: Allocator, path: []const u8, bytes: []const u8) !?[]u8 {
    const parent = if (std.fs.path.dirname(path)) |d| (if (d.len > 0) d else ".") else ".";
    const base = std.fs.path.basename(path);
    var rnd: [4]u8 = undefined;
    _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 }) catch {};
    const pid = linux.getpid();
    const tag = std.mem.readInt(u32, &rnd, .little);
    const tmp = try std.fmt.allocPrint(gpa, "{s}/.{s}.tmp.{d}.{x:0>8}", .{ parent, base, pid, tag });
    defer gpa.free(tmp);

    const fd = sys.openat(fsx.cwd, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o644) catch |err| return try formatOsError(gpa, err);
    var open = true;
    var renamed = false;
    defer {
        if (open) sys.close(fd);
        if (!renamed) sys.unlinkat(fsx.cwd, tmp, 0) catch {};
    }

    sys.writeAll(fd, bytes) catch |err| return try formatOsError(gpa, err);
    _ = sys.call(linux.fsync, .{fd}) catch |err| return try formatOsError(gpa, err);
    sys.close(fd);
    open = false;

    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const ztmp = sys.z(&za, tmp) catch |err| return try formatOsError(gpa, err);
    const zdst = sys.z(&zb, path) catch |err| return try formatOsError(gpa, err);
    _ = sys.call(linux.renameat, .{ fsx.cwd, ztmp.ptr, fsx.cwd, zdst.ptr }) catch |err| {
        return try formatOsError(gpa, err);
    };
    renamed = true;
    atomic.fsyncDir(parent) catch {};
    return null;
}

/// Convert raw argument bytes to UTF-8, or return a diagnostic with lossy
/// replacement characters matching `util::os_to_string`.
pub fn osToString(gpa: Allocator, arg: []const u8) !union(enum) { ok: []const u8, err: []u8 } {
    if (std.unicode.utf8ValidateSlice(arg)) return .{ .ok = arg };
    var lossy: std.ArrayList(u8) = .empty;
    defer lossy.deinit(gpa);
    var i: usize = 0;
    while (i < arg.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(arg[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= arg.len and std.unicode.utf8ValidateSlice(arg[i .. i + seq_len])) {
            try lossy.appendSlice(gpa, arg[i .. i + seq_len]);
            i += seq_len;
        } else {
            try lossy.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return .{ .err = try std.fmt.allocPrint(gpa, "argument is not valid UTF-8: `{s}`", .{lossy.items}) };
}

/// Split `--flag=value` even when `value` contains arbitrary non-UTF-8 bytes
/// (matches `util::split_os_flag_value`).
pub const FlagValue = struct {
    flag: []const u8,
    value: []const u8,
};

pub fn splitOsFlagValue(arg: []const u8) ?FlagValue {
    const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return null;
    if (eq < 2 or !std.mem.startsWith(u8, arg, "--")) return null;
    const flag = arg[0..eq];
    if (!std.unicode.utf8ValidateSlice(flag)) return null;
    return .{ .flag = flag, .value = arg[eq + 1 ..] };
}

/// Seconds rounded to the nearest millisecond (matches `run::seconds`).
pub fn roundMillisSeconds(elapsed_ns: i128) f64 {
    if (elapsed_ns <= 0) return 0.0;
    const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    return @round(secs * 1000.0) / 1000.0;
}

/// Monotonic time in nanoseconds (`CLOCK_MONOTONIC`).
pub fn monotonicNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + @as(i128, ts.nsec);
}

/// Wall-clock UTC epoch milliseconds (`CLOCK_REALTIME`).
pub fn realtimeMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

test "splitOsFlagValue splits UTF-8 flag with arbitrary value bytes" {
    const good = splitOsFlagValue("--metrics-file=/tmp/a\x80b").?;
    try std.testing.expectEqualStrings("--metrics-file", good.flag);
    try std.testing.expectEqualStrings("/tmp/a\x80b", good.value);
    try std.testing.expect(splitOsFlagValue("-x=1") == null);
    try std.testing.expect(splitOsFlagValue("plain=1") == null);
    try std.testing.expect(splitOsFlagValue("--flag") == null);
}

test "osToString formats non-UTF-8 with replacement character" {
    const gpa = std.testing.allocator;
    const r = try osToString(gpa, "bad-\x80.txt");
    switch (r) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| {
            defer gpa.free(msg);
            try std.testing.expectEqualStrings("argument is not valid UTF-8: `bad-\xef\xbf\xbd.txt`", msg);
        },
    }
}

test "roundMillisSeconds matches millisecond rounding" {
    try std.testing.expectEqual(@as(f64, 0.0), roundMillisSeconds(0));
    try std.testing.expectEqual(@as(f64, 1.235), roundMillisSeconds(1_234_600_000));
}

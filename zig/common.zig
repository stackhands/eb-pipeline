//! Shared Linux/CLI primitives for the Zig `eb-pipeline` binaries, built on
//! `zig-common` while matching the exact CLI contracts verified by
//! `tests/*.rs`.
const std = @import("std");
const builtin = @import("builtin");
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

/// Format a `sys.Error` (or broader read/file error) in Rust's `std::io::Error`
/// style (`"<strerror> (os error N)"`), or `"not a regular file"` for `error.NotRegularFile`.
pub fn formatOsError(gpa: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (err == error.NotRegularFile) {
        return gpa.dupe(u8, "not a regular file");
    }
    if (err == error.InvalidUtf8) {
        return gpa.dupe(u8, "stream did not contain valid UTF-8");
    }
    if (err == error.StreamTooLong) {
        return gpa.dupe(u8, "file is too large");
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
            else => .IO,
        };
    }
    return formatErrno(gpa, e);
}

/// Format a raw Linux errno as `"<strerror> (os error N)"`.
pub fn formatErrno(gpa: Allocator, e: linux.E) ![]u8 {
    const code: u32 = @backingInt(e);
    if (sys.errnoText(e)) |text| {
        return std.fmt.allocPrint(gpa, "{s} (os error {d})", .{ text, code });
    }
    return std.fmt.allocPrint(gpa, "os error {d}", .{code});
}

/// Write all bytes to standard output (`fd 1`), treating a closed pipe
/// (`EPIPE`) as successful completion and returning the raw formatted OS error
/// string on any other write failure (null on success).
pub fn writeStdoutRaw(gpa: Allocator, bytes: []const u8) !?[]u8 {
    const saved = sys.ignorePipeSignal();
    defer saved.restore();
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(1, bytes[off..].ptr, bytes.len - off);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => {
                if (rc == 0) {
                    return try gpa.dupe(u8, "write zero");
                }
                off += rc;
            },
            .INTR => continue,
            .PIPE => return null,
            else => return try formatErrno(gpa, e),
        }
    }
    return null;
}

/// Write all bytes to standard output (`fd 1`), treating a closed pipe
/// (`EPIPE`) as successful completion and formatting any other write error as
/// `"{prefix}: <os error>"`.
pub fn writeStdoutPrefixed(gpa: Allocator, bytes: []const u8, prefix: []const u8) !?[]u8 {
    if (try writeStdoutRaw(gpa, bytes)) |raw| {
        defer gpa.free(raw);
        return try std.fmt.allocPrint(gpa, "{s}: {s}", .{ prefix, raw });
    }
    return null;
}

/// Write all bytes to standard output (`fd 1`), treating a closed pipe
/// (`EPIPE`) as successful completion and formatting any other write error as
/// `"cannot write stdout: <os error>"`.
pub fn writeStdoutChecked(gpa: Allocator, bytes: []const u8) !?[]u8 {
    return writeStdoutPrefixed(gpa, bytes, "cannot write stdout");
}

/// Open a regular input file without blocking on a FIFO or special file,
/// following symlinks (matches `util::open_regular_file`).
pub fn openRegularFile(path: []const u8) sys.Error!sys.fd_t {
    sys.last_errno = .SUCCESS;
    const opened = try fsx.openRegular(fsx.cwd, path, true);
    return opened.fd;
}

/// Read an entire regular file as raw bytes without blocking on non-regular files.
pub fn readRegularFile(gpa: Allocator, path: []const u8, limit: usize) (sys.Error || Allocator.Error || error{StreamTooLong})![]u8 {
    const fd = try openRegularFile(path);
    defer sys.close(fd);
    return try fsx.readAll(gpa, fd, limit);
}

/// Read an entire regular file as UTF-8 bytes without blocking on non-regular files.
pub fn readTextFile(gpa: Allocator, path: []const u8, limit: usize) (sys.Error || Allocator.Error || error{ StreamTooLong, InvalidUtf8 })![]u8 {
    const bytes = try readRegularFile(gpa, path, limit);
    errdefer gpa.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

/// `flock` on an `O_PATH` descriptor returns `EBADF`, so the access-mode open leaves `O_PATH` clear.
fn lockOpenFlags(flags: linux.O) linux.O {
    var f = flags;
    f.NONBLOCK = true;
    f.NOFOLLOW = true;
    f.CLOEXEC = true;
    return f;
}

const LockKind = union(enum) {
    regular: void,
    absent: void,
    refused: sys.Error,
};

/// Linux `open(2)` ignores `O_CREAT` when `O_PATH` is set.
fn classifyLock(path: []const u8) sys.Error!LockKind {
    sys.last_errno = .SUCCESS;
    const pfd = sys.openat(fsx.cwd, path, .{
        .PATH = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.NotFound => return .absent,
        else => return err,
    };
    defer sys.close(pfd);
    const st = try fsx.fstat(pfd);
    if (st.isReg()) return .regular;
    sys.last_errno = .SUCCESS;
    if (st.isDir()) return .{ .refused = error.IsDir };
    if (st.isLink()) return .{ .refused = error.SymLink };
    return .{ .refused = error.NotRegularFile };
}

fn finishLock(path: []const u8, flags: linux.O, mode: linux.mode_t) sys.Error!sys.fd_t {
    sys.last_errno = .SUCCESS;
    const fd = sys.openat(fsx.cwd, path, flags, mode) catch |err| {
        if (sys.last_errno == .NXIO) return error.NotRegularFile;
        return err;
    };
    const st = fsx.fstat(fd) catch |err| {
        sys.close(fd);
        return err;
    };
    if (st.isReg()) return fd;
    sys.close(fd);
    sys.last_errno = .SUCCESS;
    if (st.isDir()) return error.IsDir;
    if (st.isLink()) return error.SymLink;
    return error.NotRegularFile;
}

/// Lock the open file `fd` for this process alone. AGAIN when another process
/// has it and `wait` is false.
///
/// On GPFS a flock can stay on its own node, so a file there gets a record
/// lock. A process drops that one when it closes any descriptor of the file,
/// so keep one open at a time.
pub fn lockOnEveryNode(fd: sys.fd_t, wait: bool) linux.E {
    const lock = std.posix.LOCK;
    const on_gpfs = if (fsx.fstatfs(fd)) |fs| zc.fsprofile.classifyMagic(@bitCast(fs.fs_type)) == .gpfs else |_| false;
    if (on_gpfs) return recordLock(fd, wait);
    return linux.errno(linux.flock(fd, @as(i32, if (wait) lock.EX else lock.EX | lock.NB)));
}

fn recordLock(fd: sys.fd_t, wait: bool) linux.E {
    var whole: linux.Flock = std.mem.zeroes(linux.Flock);
    whole.type = linux.F.WRLCK;
    const cmd: i32 = if (wait) linux.F.SETLKW else linux.F.SETLK;
    const answer = linux.errno(linux.fcntl(fd, cmd, @intFromPtr(&whole)));
    return if (answer == .ACCES) .AGAIN else answer;
}

fn openExistingLock(path: []const u8, flags: linux.O, mode: linux.mode_t) sys.Error!sys.fd_t {
    return finishLock(path, lockOpenFlags(flags), mode);
}

/// Open or create the lock file at `path` for `flock(2)`.
/// `flags` supplies the access mode and `O_CREAT`.
/// An existing node is classified with `O_PATH` and `O_NOFOLLOW`, so that open does not join a FIFO.
/// A FIFO, socket or device at `path` returns `error.NotRegularFile`.
pub fn openLock(path: []const u8, flags: linux.O, mode: linux.mode_t) sys.Error!sys.fd_t {
    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        switch (try classifyLock(path)) {
            .regular => return openExistingLock(path, flags, mode),
            .refused => |err| return err,
            .absent => {
                if (!flags.CREAT) return error.NotFound;
                var f = lockOpenFlags(flags);
                f.CREAT = true;
                f.EXCL = true;
                const fd = finishLock(path, f, mode) catch |err| switch (err) {
                    error.Exists => {
                        if (flags.EXCL) return error.Exists;
                        continue;
                    },
                    else => return err,
                };
                return fd;
            },
        }
    }
    return switch (try classifyLock(path)) {
        .regular => openExistingLock(path, flags, mode),
        .refused => |err| err,
        .absent => if (flags.CREAT) error.Exists else error.NotFound,
    };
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
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            const pst = fsx.statAt(fsx.cwd, parent, true) catch |err| {
                return try formatOsError(gpa, err);
            };
            if (!pst.isDir()) {
                return try formatErrno(gpa, .NOTDIR);
            }
        }
    }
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

/// Format arbitrary bytes as UTF-8, replacing invalid UTF-8 sequences with
/// U+FFFD (matching Rust's `OsStr::to_string_lossy` / `Path::display`).
pub fn displayLossy(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return gpa.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
            try out.appendSlice(gpa, bytes[i .. i + seq_len]);
            i += seq_len;
        } else {
            try out.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Consume the next non-empty command-line value, refusing another `--` long
/// option as that value (matches `util::separate_os_value`).
pub fn separateOsValue(args: []const []const u8, idx: *usize) ?[]const u8 {
    if (idx.* >= args.len) return null;
    const v = args[idx.*];
    idx.* += 1;
    if (v.len == 0 or std.mem.startsWith(u8, v, "--")) return null;
    return v;
}

/// Non-empty valid-UTF-8 environment variable value (matches `util::env_value`).
pub fn envValue(e: env.Env, name: []const u8) ?[]const u8 {
    const val = e.get(name) orelse return null;
    if (val.len == 0) return null;
    if (!std.unicode.utf8ValidateSlice(val)) return null;
    return val;
}

fn parentDir(path: []const u8) []const u8 {
    if (std.fs.path.dirname(path)) |d| {
        if (d.len > 0) return d;
    }
    return ".";
}

/// Resolve a path as far as the filesystem permits (matches `util::resolved_path`).
pub fn resolvedPath(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    var rbuf: [sys.path_max]u8 = undefined;
    if (fsx.realpath(fsx.cwd, path, &rbuf)) |real| {
        return gpa.dupe(u8, real);
    } else |_| {}

    const parent = parentDir(path);
    const base = std.fs.path.basename(path);
    if (base.len > 0) {
        if (fsx.realpath(fsx.cwd, parent, &rbuf)) |real_parent| {
            return std.fs.path.join(gpa, &.{ real_parent, base });
        } else |_| {}
    }

    if (std.fs.path.isAbsolute(path)) {
        return gpa.dupe(u8, path);
    }
    if (fsx.realpath(fsx.cwd, ".", &rbuf)) |here| {
        return std.fs.path.join(gpa, &.{ here, path });
    } else |_| {}
    return gpa.dupe(u8, path);
}

/// Whether two paths name the same file, including through symbolic or hard
/// links (matches `util::paths_alias`).
pub fn pathsAlias(gpa: Allocator, path_a: []const u8, path_b: []const u8) Allocator.Error!bool {
    const ra = try resolvedPath(gpa, path_a);
    defer gpa.free(ra);
    const rb = try resolvedPath(gpa, path_b);
    defer gpa.free(rb);
    if (std.mem.eql(u8, ra, rb)) return true;

    const sta = fsx.statAt(fsx.cwd, path_a, true) catch return false;
    const stb = fsx.statAt(fsx.cwd, path_b, true) catch return false;
    return sta.dev == stb.dev and sta.ino == stb.ino;
}

pub const NamedInput = struct {
    option: []const u8,
    path: ?[]const u8,
};

/// Refuse an output path that aliases any input path (`"-"` means stdout).
/// Returns an owned error string on conflict, or `null` when safe.
pub fn refuseOutputAlias(
    gpa: Allocator,
    output_option: []const u8,
    output: ?[]const u8,
    inputs: []const NamedInput,
) Allocator.Error!?[]u8 {
    const out_path = output orelse return null;
    if (std.mem.eql(u8, out_path, "-")) return null;
    for (inputs) |inp| {
        const in_path = inp.path orelse continue;
        if (try pathsAlias(gpa, in_path, out_path)) {
            const res = try resolvedPath(gpa, in_path);
            defer gpa.free(res);
            const shown = try displayLossy(gpa, res);
            defer gpa.free(shown);
            return try std.fmt.allocPrint(
                gpa,
                "{s} and {s} must name different files, both resolve to {s}",
                .{ inp.option, output_option, shown },
            );
        }
    }
    return null;
}

/// Why a duration in seconds is invalid (matches `util::DurationError`).
pub const DurationError = enum {
    invalid,
    too_large,
};

/// Validate a duration in seconds with an optional exclusive upper bound
/// (matches `util::checked_duration_seconds`).
pub fn checkedDurationSeconds(seconds: f64, max_seconds: ?f64) union(enum) { ok: f64, err: DurationError } {
    if (!std.math.isFinite(seconds) or seconds < 0.0) {
        return .{ .err = .invalid };
    }
    if (max_seconds) |max| {
        if (seconds >= max) return .{ .err = .too_large };
    }
    return .{ .ok = seconds };
}

/// Parse a JSON file written by `producer` (matches `exit::read_json_output`).
/// Numbers are preserved as `.number_string` for exact integer/float/overflow handling.
pub const JsonLoad = union(enum) {
    ok: struct {
        bytes: []u8,
        parsed: std.json.Parsed(std.json.Value),
    },
    err: []u8,
};

pub fn readJsonOutput(gpa: Allocator, path: []const u8, producer: []const u8) !JsonLoad {
    const shown = try displayLossy(gpa, path);
    defer gpa.free(shown);

    const fd = openRegularFile(path) catch |err| {
        const os_err = try formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, os_err }) };
    };
    defer sys.close(fd);

    const max_json_bytes: usize = 256 * 1024 * 1024;
    const bytes = fsx.readAll(gpa, fd, max_json_bytes) catch |err| {
        const detail = switch (err) {
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| try formatOsError(gpa, e),
        };
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ shown, detail }) };
    };
    errdefer gpa.free(bytes);

    if (!std.unicode.utf8ValidateSlice(bytes)) {
        gpa.free(bytes);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} wrote invalid JSON to {s}: invalid UTF-8", .{ producer, shown }) };
    }

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        const detail = formatJsonParseError(bytes, err);
        gpa.free(bytes);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} wrote invalid JSON to {s}: {s}", .{ producer, shown, detail }) };
    };
    return .{ .ok = .{ .bytes = bytes, .parsed = parsed } };
}

fn formatJsonParseError(bytes: []const u8, err: anyerror) []const u8 {
    if (err == error.UnexpectedEndOfInput) {
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        if (trimmed.len > 0) {
            if (trimmed[0] == '{') return "EOF while parsing an object";
            if (trimmed[0] == '[') return "EOF while parsing a list";
            if (trimmed[0] == '"') return "EOF while parsing a string";
        }
        return "EOF while parsing a value";
    }
    return @errorName(err);
}

/// Extract an `i64` from a `std.json.Value` (matches `serde_json::Number::as_i64`,
/// rejecting fractional or scientific notation).
pub fn jsonAsI64(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Extract a `u64` from a `std.json.Value` (matches `serde_json::Number::as_u64`).
pub fn jsonAsU64(v: std.json.Value) ?u64 {
    return switch (v) {
        .integer => |n| if (n >= 0) @as(u64, @intCast(n)) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

/// Extract a finite `f64` from a `std.json.Value` (matches `serde_json::Number::as_f64`).
pub fn jsonAsF64(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |n| @as(f64, @floatFromInt(n)),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch break :blk null;
            if (!std.math.isFinite(f)) break :blk null;
            break :blk f;
        },
        else => null,
    };
}

/// Package name and version of an easyconfig file name `Name-version[-toolchain].eb`
/// (matches `util::package_of`).
pub const PackageName = struct {
    name: []u8,
    version: ?[]u8,

    pub fn deinit(self: PackageName, gpa: Allocator) void {
        gpa.free(self.name);
        if (self.version) |v| gpa.free(v);
    }
};

pub fn packageOf(gpa: Allocator, easyconfig: []const u8) Allocator.Error!PackageName {
    const base = if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |idx|
        easyconfig[idx + 1 ..]
    else
        easyconfig;
    const stem = if (std.mem.endsWith(u8, base, ".eb"))
        base[0 .. base.len - 3]
    else
        base;

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, stem, '-');
    while (it.next()) |p| try parts.append(gpa, p);

    var i: usize = 0;
    while (i < parts.items.len) : (i += 1) {
        if (i > 0 and parts.items[i].len > 0 and std.ascii.isDigit(parts.items[i][0])) {
            break;
        }
    }

    var name_buf: std.ArrayList(u8) = .empty;
    errdefer name_buf.deinit(gpa);
    for (parts.items[0..i], 0..) |part, idx| {
        if (idx > 0) try name_buf.append(gpa, '-');
        try name_buf.appendSlice(gpa, part);
    }
    const name = try name_buf.toOwnedSlice(gpa);
    errdefer gpa.free(name);
    const version = if (i < parts.items.len) try gpa.dupe(u8, parts.items[i]) else null;
    return .{ .name = name, .version = version };
}

/// Module path of an easyconfig relative to `<modules_root>/all`, without `.eb`
/// (matches `plan::module_rel`).
pub fn moduleRel(gpa: Allocator, easyconfig: []const u8) Allocator.Error!?[]u8 {
    const pkg = try packageOf(gpa, easyconfig);
    defer pkg.deinit(gpa);

    const base = if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |idx|
        easyconfig[idx + 1 ..]
    else
        easyconfig;
    const stem = if (std.mem.endsWith(u8, base, ".eb"))
        base[0 .. base.len - 3]
    else
        base;

    if (!std.mem.startsWith(u8, stem, pkg.name)) return null;
    if (stem.len <= pkg.name.len or stem[pkg.name.len] != '-') return null;
    const version = stem[pkg.name.len + 1 ..];
    return try std.fmt.allocPrint(gpa, "{s}/{s}", .{ pkg.name, version });
}

fn isLeapYear(year: u32) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

/// Whether `s` is a valid UTC log stamp `YYYYMMDD_HHMMSS` (matches `util::is_log_stamp`).
pub fn isLogStamp(s: []const u8) bool {
    if (s.len != 15 or s[8] != '_') return false;
    for (s[0..8]) |c| if (!std.ascii.isDigit(c)) return false;
    for (s[9..15]) |c| if (!std.ascii.isDigit(c)) return false;

    const year = std.fmt.parseInt(u32, s[0..4], 10) catch return false;
    const month = std.fmt.parseInt(u32, s[4..6], 10) catch return false;
    const day = std.fmt.parseInt(u32, s[6..8], 10) catch return false;
    const hour = std.fmt.parseInt(u32, s[9..11], 10) catch return false;
    const min = std.fmt.parseInt(u32, s[11..13], 10) catch return false;
    const sec = std.fmt.parseInt(u32, s[13..15], 10) catch return false;

    if (month < 1 or month > 12) return false;
    const max_day: u32 = switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => unreachable,
    };
    if (day < 1 or day > max_day) return false;
    if (hour > 23 or min > 59 or sec > 59) return false;
    return true;
}

var temp_dir_seq: std.atomic.Value(u64) = .init(0);

pub const DirResult = union(enum) {
    ok: []u8,
    err: []u8,
};

/// Create a fresh mode-0700 private directory under `parent`, refusing any
/// pre-existing path or symlink (`util::private_dir_in`).
pub fn privateDirIn(gpa: Allocator, parent: []const u8, prefix: []const u8) !DirResult {
    if (!tempPrefixOk(prefix)) {
        return .{ .err = try gpa.dupe(u8, "temporary directory prefix must be one safe component") };
    }
    const parent_fd = sys.openat(fsx.cwd, parent, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return .{ .err = try formatOsError(gpa, err) };
    };
    defer sys.close(parent_fd);
    const now_ns: u128 = blk: {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        if (ts.sec < 0) break :blk 0;
        break :blk @as(u128, @intCast(ts.sec)) * 1_000_000_000 + @as(u128, @intCast(ts.nsec));
    };
    const pid = linux.getpid();
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const seq = temp_dir_seq.fetchAdd(1, .monotonic);
        const name = try std.fmt.allocPrint(gpa, "{s}-{d}-{d}-{d}", .{ prefix, pid, now_ns, seq });
        defer gpa.free(name);
        var zbuf: [sys.path_max:0]u8 = undefined;
        const zp = sys.z(&zbuf, name) catch |err| {
            return .{ .err = try formatOsError(gpa, err) };
        };
        if (sys.call(linux.mkdirat, .{ parent_fd, zp.ptr, @as(linux.mode_t, 0o700) })) |_| {
            const fd = sys.openat(parent_fd, name, .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
            }, 0) catch |err| {
                sys.unlinkat(parent_fd, name, sys.AT.REMOVEDIR) catch {};
                return .{ .err = try formatOsError(gpa, err) };
            };
            defer sys.close(fd);
            const st = fsx.fstat(fd) catch |err| {
                sys.unlinkat(parent_fd, name, sys.AT.REMOVEDIR) catch {};
                return .{ .err = try formatOsError(gpa, err) };
            };
            if (st.uid != linux.geteuid() or (st.perm() & 0o077) != 0) {
                sys.unlinkat(parent_fd, name, sys.AT.REMOVEDIR) catch {};
                return .{ .err = try gpa.dupe(u8, "temporary directory is not private") };
            }
            sys.fchmod(fd, 0o700) catch |err| {
                sys.unlinkat(parent_fd, name, sys.AT.REMOVEDIR) catch {};
                return .{ .err = try formatOsError(gpa, err) };
            };
            return .{ .ok = try std.fs.path.join(gpa, &.{ parent, name }) };
        } else |err| switch (err) {
            error.Exists => continue,
            else => return .{ .err = try formatOsError(gpa, err) },
        }
    }
    const shown = try displayLossy(gpa, parent);
    defer gpa.free(shown);
    return .{ .err = try std.fmt.allocPrint(gpa, "no unused name for a `{s}` directory in {s}", .{ prefix, shown }) };
}

fn tempPrefixOk(prefix: []const u8) bool {
    if (prefix.len == 0 or prefix.len > 32) return false;
    for (prefix) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// Create a fresh mode-0700 private temporary directory under `$TMPDIR` (or
/// `/tmp`), refusing any pre-existing path or symlink (`util::private_temp_dir`).
pub fn privateTempDir(gpa: Allocator, env_map: env.Env, prefix: []const u8) !DirResult {
    const parent = blk: {
        if (env_map.get("TMPDIR")) |d| {
            if (d.len > 0) break :blk d;
        }
        break :blk "/tmp";
    };
    return privateDirIn(gpa, parent, prefix);
}

/// Best-effort recursive removal of a directory tree without following symlinks.
pub fn removeTree(gpa: Allocator, path: []const u8) void {
    const dir_fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0) catch {
        sys.unlinkat(fsx.cwd, path, 0) catch {};
        return;
    };
    const root_dev = if (fsx.fstat(dir_fd)) |st| st.dev else |_| {
        sys.close(dir_fd);
        return;
    };
    const complete = removeTreeFd(gpa, dir_fd, root_dev);
    sys.close(dir_fd);
    if (complete) sys.unlinkat(fsx.cwd, path, sys.AT.REMOVEDIR) catch {};
}

fn removeTreeFd(gpa: Allocator, dir_fd: sys.fd_t, root_dev: u64) bool {
    const Entry = struct { name: []u8, is_dir: bool };
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |ent| gpa.free(ent.name);
        entries.deinit(gpa);
    }

    var dents: [16 * 1024]u8 align(8) = undefined;
    var listed = true;
    while (listed) {
        const rc = linux.getdents64(dir_fd, &dents, dents.len);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            listed = false;
            break;
        }
        if (rc == 0) break;
        var pos: usize = 0;
        while (pos < rc) {
            const rec = fsx.direntAt(&dents, pos, rc) catch {
                listed = false;
                break;
            };
            pos = rec.next;
            if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
            const is_dir = rec.type == linux.DT.DIR or rec.type == linux.DT.UNKNOWN;
            const duped = gpa.dupe(u8, rec.name) catch {
                listed = false;
                break;
            };
            entries.append(gpa, .{ .name = duped, .is_dir = is_dir }) catch {
                gpa.free(duped);
                listed = false;
                break;
            };
        }
    }
    if (!listed) return false;

    for (entries.items) |ent| {
        if (ent.is_dir) {
            const child = sys.openat(dir_fd, ent.name, .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
            }, 0) catch {
                sys.unlinkat(dir_fd, ent.name, 0) catch {};
                continue;
            };
            const st = fsx.fstat(child) catch {
                sys.close(child);
                return false;
            };
            if (st.dev != root_dev or !st.isDir()) {
                sys.close(child);
                sys.unlinkat(dir_fd, ent.name, 0) catch {};
                continue;
            }
            const child_done = removeTreeFd(gpa, child, root_dev);
            sys.close(child);
            if (!child_done) return false;
            sys.unlinkat(dir_fd, ent.name, sys.AT.REMOVEDIR) catch {};
        } else {
            sys.unlinkat(dir_fd, ent.name, 0) catch {};
        }
    }
    return true;
}

pub const Exit = struct {
    pub const ok: u8 = 0;
    pub const failed: u8 = 1;
    pub const usage: u8 = 2;
    pub const pending: u8 = 75;
    pub const tempfail: u8 = 75;
    pub const refused: u8 = 78;
    pub const sigint: u8 = 130;
    pub const sigterm: u8 = 143;
};

/// Append a JSON-quoted UTF-8 string (matching `serde_json` escaping).
pub fn writeJsonString(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                const hex = "0123456789abcdef";
                try out.appendSlice(gpa, &[_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] });
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

/// Lowercase hex SHA-256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

/// Resolve the canonical absolute path of `path` using `fsx.realpath`.
pub fn realpathAlloc(gpa: Allocator, path: []const u8) (sys.Error || Allocator.Error)![]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const rp = try fsx.realpath(fsx.cwd, path, &buf);
    return gpa.dupe(u8, rp);
}

/// Path of the running executable via `/proc/self/exe`.
pub fn selfExePath(gpa: Allocator) Allocator.Error!?[]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const rc = linux.readlinkat(fsx.cwd, "/proc/self/exe", &buf, buf.len);
    const e = linux.errno(rc);
    if (e != .SUCCESS or rc == 0) return null;
    return try gpa.dupe(u8, buf[0..rc]);
}

/// Canonical path of the running executable, falling back to `"eb-pipeline"`
/// (`util::self_exe`).
pub fn selfExeOrDefault(gpa: Allocator) Allocator.Error![]u8 {
    if (try selfExePath(gpa)) |p| {
        const canon = realpathAlloc(gpa, p) catch return p;
        gpa.free(p);
        return canon;
    }
    return gpa.dupe(u8, "eb-pipeline");
}

/// UTC civil date/time decomposed from Unix epoch seconds (Howard Hinnant).
pub const UtcDateTime = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    min: u8,
    sec: u8,
};

pub fn utcFromEpoch(epoch_sec: i64) UtcDateTime {
    const day_secs: i64 = 86400;
    const days = @divFloor(epoch_sec, day_secs);
    const rem: u32 = @intCast(@mod(epoch_sec, day_secs));
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: i32 = @intCast(y + @as(i64, if (m <= 2) 1 else 0));
    return .{
        .year = year,
        .month = m,
        .day = d,
        .hour = @intCast(rem / 3600),
        .min = @intCast((rem % 3600) / 60),
        .sec = @intCast(rem % 60),
    };
}

fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
    const y = y_in - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const mp: u64 = if (m > 2) m - 3 else m + 9;
    const doy: u64 = (153 * mp + 2) / 5 + d - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

pub fn nowTimespec() linux.timespec {
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(.REALTIME, &ts);
    return ts;
}

pub fn monoNanos() u128 {
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    if (ts.sec < 0) return 0;
    return @as(u128, @intCast(ts.sec)) * 1_000_000_000 + @as(u128, @intCast(ts.nsec));
}

pub fn formatRfc3339(gpa: Allocator, ts: linux.timespec) Allocator.Error![]u8 {
    const dt = utcFromEpoch(ts.sec);
    const nsec: u32 = if (ts.nsec < 0) 0 else @intCast(@min(ts.nsec, 999_999_999));
    return std.fmt.allocPrint(gpa, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}+00:00", .{
        @as(u32, @intCast(@max(dt.year, 0))),
        dt.month,
        dt.day,
        dt.hour,
        dt.min,
        dt.sec,
        nsec,
    });
}

pub fn nowUtcRfc3339(gpa: Allocator) Allocator.Error![]u8 {
    return formatRfc3339(gpa, nowTimespec());
}

pub fn nowUtcStamp(gpa: Allocator) Allocator.Error![]u8 {
    const dt = utcFromEpoch(nowTimespec().sec);
    return std.fmt.allocPrint(gpa, "{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
        @as(u32, @intCast(@max(dt.year, 0))),
        dt.month,
        dt.day,
        dt.hour,
        dt.min,
        dt.sec,
    });
}

/// Parse an RFC 3339 date-time string into Unix epoch seconds as `f64`.
pub fn parseRfc3339Seconds(s: []const u8) ?f64 {
    if (s.len < 20) return null;
    if (s[4] != '-' or s[7] != '-' or s[13] != ':' or s[16] != ':') return null;
    if (s[10] != 'T' and s[10] != 't' and s[10] != ' ') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u32, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u32, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u32, s[11..13], 10) catch return null;
    const min = std.fmt.parseInt(u32, s[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(u32, s[17..19], 10) catch return null;
    if (month < 1 or month > 12) return null;
    const max_day: u32 = switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(@intCast(@max(year, 0)))) 29 else 28,
        else => unreachable,
    };
    if (day < 1 or day > max_day) return null;
    if (hour > 23 or min > 59 or sec > 60) return null;

    var pos: usize = 19;
    var frac_ns: u64 = 0;
    if (pos < s.len and s[pos] == '.') {
        pos += 1;
        const frac_start = pos;
        var scale: u64 = 100_000_000;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {
            if (scale > 0) {
                frac_ns += @as(u64, s[pos] - '0') * scale;
                scale /= 10;
            }
        }
        if (pos == frac_start) return null;
    }

    var offset_secs: i64 = 0;
    if (pos >= s.len) return null;
    if (s[pos] == 'Z' or s[pos] == 'z') {
        pos += 1;
    } else if (s[pos] == '+' or s[pos] == '-') {
        const sign: i64 = if (s[pos] == '+') 1 else -1;
        if (pos + 6 > s.len or s[pos + 3] != ':') return null;
        const oh = std.fmt.parseInt(i64, s[pos + 1 .. pos + 3], 10) catch return null;
        const om = std.fmt.parseInt(i64, s[pos + 4 .. pos + 6], 10) catch return null;
        if (oh > 23 or om > 59) return null;
        offset_secs = sign * (oh * 3600 + om * 60);
        pos += 6;
    } else {
        return null;
    }
    if (pos != s.len) return null;

    const days = daysFromCivil(year, month, day);
    const epoch_sec = days * 86400 + @as(i64, hour) * 3600 + @as(i64, min) * 60 + @as(i64, sec) - offset_secs;
    return @as(f64, @floatFromInt(epoch_sec)) + @as(f64, @floatFromInt(frac_ns)) / 1_000_000_000.0;
}

/// Write a `std.json.Value` pretty-printed with 2-space indent and sorted object keys.
pub fn writePrettyJsonValue(out: *std.ArrayList(u8), gpa: Allocator, v: std.json.Value, depth: usize) Allocator.Error!void {
    switch (v) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |n| try out.print(gpa, "{d}", .{n}),
        .float => |f| {
            if (!std.math.isFinite(f)) {
                try out.appendSlice(gpa, "null");
            } else {
                try out.print(gpa, "{d}", .{f});
            }
        },
        .number_string => |s| try out.appendSlice(gpa, s),
        .string => |s| try writeJsonString(out, gpa, s),
        .array => |arr| {
            if (arr.items.len == 0) {
                try out.appendSlice(gpa, "[]");
                return;
            }
            try out.appendSlice(gpa, "[\n");
            for (arr.items, 0..) |item, idx| {
                if (idx > 0) try out.appendSlice(gpa, ",\n");
                try out.appendNTimes(gpa, ' ', (depth + 1) * 2);
                try writePrettyJsonValue(out, gpa, item, depth + 1);
            }
            try out.append(gpa, '\n');
            try out.appendNTimes(gpa, ' ', depth * 2);
            try out.append(gpa, ']');
        },
        .object => |obj| {
            if (obj.count() == 0) {
                try out.appendSlice(gpa, "{}");
                return;
            }
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(gpa);
            var it = obj.iterator();
            while (it.next()) |ent| try keys.append(gpa, ent.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            try out.appendSlice(gpa, "{\n");
            for (keys.items, 0..) |k, idx| {
                if (idx > 0) try out.appendSlice(gpa, ",\n");
                try out.appendNTimes(gpa, ' ', (depth + 1) * 2);
                try writeJsonString(out, gpa, k);
                try out.appendSlice(gpa, ": ");
                try writePrettyJsonValue(out, gpa, obj.get(k).?, depth + 1);
            }
            try out.append(gpa, '\n');
            try out.appendNTimes(gpa, ' ', depth * 2);
            try out.append(gpa, '}');
        },
    }
}

/// One entry of `listDirEntries`, excluding `.` and `..`.
pub const DirName = struct {
    name: []u8,
    /// The `DT` value from the directory listing.
    dtype: u8,
};

/// Return the names of all entries (excluding `.` and `..`) in `dir_path`.
pub fn listDirNames(gpa: Allocator, dir_path: []const u8) (sys.Error || Allocator.Error)![][]u8 {
    const entries = try listDirEntries(gpa, dir_path);
    errdefer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    const out = try gpa.alloc([]u8, entries.len);
    for (entries, out) |e, *n| n.* = e.name;
    gpa.free(entries);
    return out;
}

/// Return each name in `dir_path` with the type from the directory listing.
pub fn listDirEntries(gpa: Allocator, dir_path: []const u8) (sys.Error || Allocator.Error)![]DirName {
    const dir_fd = try sys.openat(fsx.cwd, dir_path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    defer sys.close(dir_fd);

    var out: std.ArrayList(DirName) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.name);
        out.deinit(gpa);
    }

    var dents: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(dir_fd, &dents, dents.len);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            _ = try sys.result(rc);
            break;
        }
        if (rc == 0) break;
        var pos: usize = 0;
        while (pos < rc) {
            const rec = fsx.direntAt(&dents, pos, rc) catch break;
            pos = rec.next;
            if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
            try out.append(gpa, .{ .name = try gpa.dupe(u8, rec.name), .dtype = rec.type });
        }
    }
    return out.toOwnedSlice(gpa);
}

test "moduleRel matches easyconfig naming conventions" {
    const gpa = std.testing.allocator;
    const a = (try moduleRel(gpa, "GROMACS-2024.1-foss-2023b.eb")).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("GROMACS/2024.1-foss-2023b", a);

    const b = (try moduleRel(gpa, "/tmp/dir/foo-bar-1.2.3-GCCcore-13.2.0.eb")).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("foo-bar/1.2.3-GCCcore-13.2.0", b);

    try std.testing.expectEqual(@as(?[]u8, null), try moduleRel(gpa, "NoVersion.eb"));
}

test "isLogStamp validates calendar dates and clock fields" {
    try std.testing.expect(isLogStamp("20261117_090000"));
    try std.testing.expect(isLogStamp("20240229_235959"));
    try std.testing.expect(!isLogStamp("20250229_235959"));
    try std.testing.expect(!isLogStamp("20261301_000000"));
    try std.testing.expect(!isLogStamp("20261117_240000"));
    try std.testing.expect(!isLogStamp("20261117-090000"));
    try std.testing.expect(!isLogStamp("20261117_09000"));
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

fn lockChild(path: []const u8, wr: sys.fd_t) noreturn {
    var code: u8 = 3;
    if (openLock(path, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600)) |fd| {
        sys.close(fd);
        code = 0;
    } else |err| {
        code = if (err == error.NotRegularFile) 1 else 2;
    }
    _ = linux.write(wr, @ptrCast(&code), 1);
    linux.exit_group(0);
}

fn probeLock(path: []const u8) !u8 {
    var pipes: [2]sys.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestUnexpectedResult;
    const rd = pipes[0];
    const wr = pipes[1];
    defer sys.close(rd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(wr);
        return error.TestUnexpectedResult;
    }
    if (pid_rc == 0) {
        sys.close(rd);
        lockChild(path, wr);
    }
    sys.close(wr);
    const pid: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    var waited: u32 = 0;
    while (waited < 100) : (waited += 1) {
        const w = linux.wait4(pid, &status, linux.W.NOHANG, null);
        if (linux.errno(w) == .SUCCESS and w != 0) break;
        const ts: linux.timespec = .{ .sec = 0, .nsec = 20 * 1_000_000 };
        _ = linux.nanosleep(&ts, null);
    } else {
        _ = linux.kill(pid, linux.SIG.KILL);
        var reaped: i32 = 0;
        _ = linux.wait4(pid, &reaped, 0, null);
        return error.TestUnexpectedResult;
    }
    var code: [1]u8 = .{9};
    const n = linux.read(rd, &code, 1);
    if (linux.errno(n) != .SUCCESS or n != 1) return error.TestUnexpectedResult;
    return code[0];
}

test "a lock for every node keeps another process out" {
    const lock = std.posix.LOCK;
    var name_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&name_buf, "/tmp/eb-pipeline-node-lock-{d}", .{linux.getpid()});
    const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true };
    const ours = try openLock(path, flags, 0o600);
    defer sys.close(ours);
    const other = try openLock(path, flags, 0o600);
    defer sys.close(other);
    defer sys.unlinkat(fsx.cwd, path, 0) catch {};
    // A lock of an open file stands for a record lock of another process.
    var record: linux.Flock = std.mem.zeroes(linux.Flock);
    record.type = linux.F.WRLCK;

    // The lock on GPFS.
    try std.testing.expectEqual(linux.E.SUCCESS, recordLock(ours, true));
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.fcntl(other, linux.F.OFD_SETLK, @intFromPtr(&record))));
    record.type = linux.F.UNLCK;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(ours, linux.F.SETLK, @intFromPtr(&record))));
    record.type = linux.F.WRLCK;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(other, linux.F.OFD_SETLK, @intFromPtr(&record))));
    try std.testing.expectEqual(linux.E.AGAIN, recordLock(ours, false));

    // The lock on any other file system.
    try std.testing.expectEqual(linux.E.SUCCESS, lockOnEveryNode(ours, true));
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(other, lock.EX | lock.NB)));
    try std.testing.expectEqual(linux.E.AGAIN, lockOnEveryNode(other, false));
}

test "openLock flag word keeps nonblock and a clear path bit" {
    const write_creat = lockOpenFlags(.{ .ACCMODE = .WRONLY, .CREAT = true });
    const read_creat = lockOpenFlags(.{ .ACCMODE = .RDWR, .CREAT = true });
    const read_keep = lockOpenFlags(.{ .ACCMODE = .RDWR });
    const exclusive = lockOpenFlags(.{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true });
    try std.testing.expect(write_creat.NONBLOCK);
    try std.testing.expect(write_creat.NOFOLLOW);
    try std.testing.expect(write_creat.CLOEXEC);
    try std.testing.expect(!write_creat.PATH);
    try std.testing.expect(write_creat.ACCMODE == .WRONLY);
    try std.testing.expect(write_creat.CREAT);
    try std.testing.expect(!write_creat.EXCL);
    try std.testing.expect(read_creat.ACCMODE == .RDWR);
    try std.testing.expect(exclusive.EXCL);
    try std.testing.expect(!read_keep.CREAT);
    if (builtin.cpu.arch == .x86_64) {
        try std.testing.expectEqual(@as(u32, 657473), @as(u32, @bitCast(write_creat)));
        try std.testing.expectEqual(@as(u32, 657474), @as(u32, @bitCast(read_creat)));
        try std.testing.expectEqual(@as(u32, 657410), @as(u32, @bitCast(read_keep)));
        try std.testing.expectEqual(@as(u32, 657602), @as(u32, @bitCast(exclusive)));
        try std.testing.expectEqual(@as(u32, 2048), @as(u32, @bitCast(write_creat)) & 2048);
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(write_creat)) & 2097152);
    }
    const fifo_mode: u32 = linux.S.IFIFO | 0o600;
    const regular_mode: u32 = linux.S.IFREG | 0o644;
    try std.testing.expectEqual(@as(u32, 4480), fifo_mode);
    try std.testing.expectEqual(@as(u32, 4096), fifo_mode & linux.S.IFMT);
    try std.testing.expectEqual(@as(u32, 33188), regular_mode);
    try std.testing.expectEqual(@as(u32, 32768), regular_mode & linux.S.IFMT);
    try std.testing.expect(!linux.S.ISREG(fifo_mode));
    try std.testing.expect(linux.S.ISFIFO(fifo_mode));
    try std.testing.expect(linux.S.ISREG(regular_mode));
    try std.testing.expect(!linux.S.ISREG(linux.S.IFSOCK | @as(u32, 0o600)));
    try std.testing.expect(!linux.S.ISREG(linux.S.IFCHR | @as(u32, 0o600)));
    try std.testing.expect(!linux.S.ISREG(linux.S.IFBLK | @as(u32, 0o600)));
    try std.testing.expectEqual(@as(u16, 6), @backingInt(linux.E.NXIO));
    try std.testing.expectEqual(@as(u16, 9), @backingInt(linux.E.BADF));
}

test "openLock refuses a FIFO lock without waiting" {
    const gpa = std.testing.allocator;
    const dir = switch (try privateDirIn(gpa, "/tmp", "lockfifo")) {
        .ok => |p| p,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer {
        removeTree(gpa, dir);
        gpa.free(dir);
    }
    const fifo = try std.fmt.allocPrint(gpa, "{s}/.summary.lock", .{dir});
    defer gpa.free(fifo);
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, fifo);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(z.ptr, linux.S.IFIFO | 0o600, 0)));
    try std.testing.expectEqual(@as(u8, 1), try probeLock(fifo));

    const reader = try sys.openat(fsx.cwd, fifo, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    defer sys.close(reader);
    try std.testing.expectEqual(@as(u8, 1), try probeLock(fifo));

    const regular = try std.fmt.allocPrint(gpa, "{s}/regular.lock", .{dir});
    defer gpa.free(regular);
    try std.testing.expectEqual(@as(u8, 0), try probeLock(regular));
    try std.testing.expectEqual(@as(u8, 0), try probeLock(regular));
}

fn fifoReader(path: []const u8, wr: sys.fd_t) noreturn {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch {
        const code: u8 = 2;
        _ = linux.write(wr, @ptrCast(&code), 1);
        linux.exit_group(0);
    };
    const ready: u8 = 1;
    if (linux.write(wr, @ptrCast(&ready), 1) != 1) linux.exit_group(0);
    var pfd = [1]linux.pollfd{.{
        .fd = fd,
        .events = linux.POLL.IN | linux.POLL.HUP,
        .revents = 0,
    }};
    const pr = linux.poll(&pfd, 1, 300);
    const saw: u8 = if (linux.errno(pr) == .SUCCESS and pr > 0) 1 else 0;
    _ = linux.write(wr, @ptrCast(&saw), 1);
    linux.exit_group(0);
}

test "openLock does not join a FIFO lock" {
    const gpa = std.testing.allocator;
    const dir = switch (try privateDirIn(gpa, "/tmp", "lockjoin")) {
        .ok => |p| p,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer {
        removeTree(gpa, dir);
        gpa.free(dir);
    }
    const fifo = try std.fmt.allocPrint(gpa, "{s}/join.lock", .{dir});
    defer gpa.free(fifo);
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, fifo);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(z.ptr, linux.S.IFIFO | 0o600, 0)));

    var pipes: [2]sys.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestUnexpectedResult;
    const rd = pipes[0];
    const wr = pipes[1];
    defer sys.close(rd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(wr);
        return error.TestUnexpectedResult;
    }
    if (pid_rc == 0) {
        sys.close(rd);
        fifoReader(fifo, wr);
    }
    sys.close(wr);
    const pid: linux.pid_t = @intCast(pid_rc);
    var ready: [1]u8 = .{0};
    if (linux.read(rd, &ready, 1) != 1 or ready[0] != 1) {
        _ = linux.kill(pid, linux.SIG.KILL);
        var reaped: i32 = 0;
        _ = linux.wait4(pid, &reaped, 0, null);
        return error.TestUnexpectedResult;
    }

    try std.testing.expectError(error.NotRegularFile, openLock(fifo, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600));
    try std.testing.expectError(error.NotRegularFile, openLock(fifo, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600));
    const st = try fsx.statAt(fsx.cwd, fifo, false);
    try std.testing.expect(!st.isReg());

    var saw: [1]u8 = .{9};
    const n = linux.read(rd, &saw, 1);
    var status: i32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u8, 0), saw[0]);
}

test "openLock refuses a symlink and a directory" {
    const gpa = std.testing.allocator;
    const dir = switch (try privateDirIn(gpa, "/tmp", "lockkind")) {
        .ok => |p| p,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer {
        removeTree(gpa, dir);
        gpa.free(dir);
    }
    const target = try std.fmt.allocPrint(gpa, "{s}/target.lock", .{dir});
    defer gpa.free(target);
    const opened = try openLock(target, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    sys.close(opened);

    const link = try std.fmt.allocPrint(gpa, "{s}/link.lock", .{dir});
    defer gpa.free(link);
    var target_z: [sys.path_max:0]u8 = undefined;
    var link_z: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&target_z, target)).ptr, fsx.cwd, (try sys.z(&link_z, link)).ptr });
    try std.testing.expectError(error.SymLink, openLock(link, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600));
    const linked = try fsx.statAt(fsx.cwd, link, false);
    try std.testing.expect(linked.isLink());
    const followed = try fsx.statAt(fsx.cwd, target, false);
    try std.testing.expect(followed.isReg());

    const sub = try std.fmt.allocPrint(gpa, "{s}/dir.lock", .{dir});
    defer gpa.free(sub);
    var sub_z: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&sub_z, sub)).ptr, @as(linux.mode_t, 0o700) });
    try std.testing.expectError(error.IsDir, openLock(sub, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600));
}

//! `eb-pipeline exec kvm`: run one job inside a disposable KVM guest as the
//! calling unprivileged user.
//!
//! virtiofsd is started with `--posix-acl`. Read-only and writable shares are
//! collapsed so no mount shadows another, and a later `--rw` cannot be an
//! ancestor of the first writable share. QEMU is started with `,enforce` on
//! the CPU model and with no network. Exit status is the guest's
//! `KB_EXIT=N`, 120 for guest init, 124 for a timeout, 125 when the guest
//! writes no status, and 2 for a refused request.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const guest = @import("guest.zig");

const sys = zc.sys;
const fsx = zc.fsx;
const Allocator = std.mem.Allocator;

pub const refused: i32 = 2;
pub const timed_out: i32 = 124;
pub const no_status: i32 = 125;

/// What `exec kvm` was asked to run. Slice fields borrow the caller's argv
/// unless `run` documents otherwise; `main` keeps them alive for the call.
pub const KvmJob = struct {
    runtime_root: ?[]const u8 = null,
    receipt_digest: []const u8 = "",
    root: []const u8 = "/",
    ro: []const []const u8 = &.{},
    rw: []const []const u8 = &.{},
    cpus: u32 = 4,
    mem: u64 = 8192,
    cpu: ?[]const u8 = null,
    home: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    logdir: ?[]const u8 = null,
    timeout: ?u64 = null,
    shell: bool = false,
    site_arch: ?[]const u8 = null,
    identity: ?[]const u8 = null,
    kvm_device: []const u8 = "/dev/kvm",
    guest_init: ?[]const u8 = null,
    guest_links: []const []const u8 = &.{},
    job: ?[]const u8 = null,
};

/// The Ice Lake candidate the KVM route was proven with.
pub const DEFAULT_CPU = "Icelake-Server-v7,vendor=GenuineIntel,hle=off,rtm=off,ibrs-all=off,la57=off,pcid=off,taa-no=off,enforce";

/// Longest kernel command line the guest kernel takes, in bytes.
pub const APPEND_LIMIT: usize = 2000;

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, err: []u8 };
}

fn say(msg: []const u8) void {
    eb.logPrint("kvm-job: {s}", .{msg});
}

fn envGet(key: []const u8) ?[]const u8 {
    return zc.env.Env.fromEnvp(std.c.environ).get(key);
}

fn isHex(s: []const u8, n: usize) bool {
    if (s.len != n) return false;
    for (s) |b| if (!std.ascii.isDigit(b) and (b < 'a' or b > 'f')) return false;
    return true;
}

fn hasCommaToken(cpu: []const u8, tok: []const u8) bool {
    var rest = cpu;
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        if (std.mem.eql(u8, rest[0..end], tok)) return true;
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
    }
    return false;
}

/// Whether the `-cpu` string enforces its model and is not a passthrough.
/// A later `enforce=off` is rejected: QEMU applies CPU properties left to right.
pub fn cpuProblem(cpu: []const u8) ?[]const u8 {
    if (cpu.len == 0) return "--cpu must contain ,enforce";
    var saw = false;
    var first = true;
    var rest = cpu;
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const tok = std.mem.trim(u8, rest[0..end], " \t");
        if (tok.len == 0) return "--cpu must contain ,enforce";
        if (first) {
            if (std.mem.startsWith(u8, tok, "host") or std.mem.startsWith(u8, tok, "max")) {
                return "host/max CPU passthrough is not allowed";
            }
            first = false;
        }
        if (std.mem.eql(u8, tok, "enforce") or std.mem.eql(u8, tok, "enforce=on")) {
            if (saw) return "--cpu sets enforce more than once";
            saw = true;
        } else if (std.mem.startsWith(u8, tok, "enforce=")) {
            return "--cpu turns enforcement off";
        }
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
    }
    if (!saw) return "--cpu must contain ,enforce";
    return null;
}

/// `kb.admission=DIGEST` for a lowercase SHA-256, written into `buf`.
pub fn admissionArgument(digest: []const u8, buf: *[77]u8) ?[]const u8 {
    if (!isHex(digest, 64)) return null;
    return std.fmt.bufPrint(buf, "kb.admission={s}", .{digest}) catch null;
}

fn badPathChar(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f or c == ':' or c == ',' or std.ascii.isWhitespace(c)) return true;
    return false;
}

/// The physical directory `path` names.
pub fn canon(gpa: Allocator, path: []const u8) Allocator.Error!Result([]u8) {
    const real = eb.realpathAlloc(gpa, path) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "not a directory: {s}", .{path}) };
    };
    const st = fsx.statAt(fsx.cwd, real, true) catch {
        gpa.free(real);
        return .{ .err = try std.fmt.allocPrint(gpa, "not a directory: {s}", .{path}) };
    };
    if (!st.isDir()) {
        gpa.free(real);
        return .{ .err = try std.fmt.allocPrint(gpa, "not a directory: {s}", .{path}) };
    }
    if (badPathChar(real)) {
        const msg = try std.fmt.allocPrint(gpa, "unsupported character in path: {s}", .{real});
        gpa.free(real);
        return .{ .err = msg };
    }
    return .{ .ok = real };
}

fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    if (std.mem.eql(u8, prefix, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    if (prefix[prefix.len - 1] == '/') return true;
    return path[prefix.len] == '/';
}

/// Deduplicate share paths and drop any directory that lies inside another.
pub fn collapseShares(gpa: Allocator, dirs: []const []const u8) Allocator.Error![]const []const u8 {
    var unique: std.ArrayList([]const u8) = .empty;
    defer unique.deinit(gpa);
    for (dirs) |d| {
        var seen = false;
        for (unique.items) |u| if (std.mem.eql(u8, u, d)) {
            seen = true;
        };
        if (!seen) try unique.append(gpa, d);
    }
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (unique.items) |d| {
        var nested = false;
        for (unique.items) |r| {
            if (!std.mem.eql(u8, r, d) and pathStartsWith(d, r)) nested = true;
        }
        if (!nested) try out.append(gpa, d);
    }
    return out.toOwnedSlice(gpa);
}

/// Deduplicate writable shares. A later share that is a strict ancestor of
/// the first is refused.
pub fn collapseRwShares(gpa: Allocator, dirs: []const []const u8) Allocator.Error!Result([]const []const u8) {
    if (dirs.len > 0) {
        const first = dirs[0];
        for (dirs[1..]) |d| {
            if (!std.mem.eql(u8, d, first) and pathStartsWith(first, d)) {
                return .{ .err = try std.fmt.allocPrint(gpa, "writable share {s} may not be an ancestor of the first writable share {s}", .{ d, first }) };
            }
        }
    }
    return .{ .ok = try collapseShares(gpa, dirs) };
}

/// Whether `path` is visible in the guest.
pub fn visible(path: []const u8, root: []const u8, shares: []const []const u8) bool {
    for (shares) |d| if (pathStartsWith(path, d)) return true;
    return std.mem.eql(u8, root, "/");
}

/// The last `KB_EXIT=N` the guest wrote.
pub fn guestExit(status: []const u8) ?i32 {
    var end = status.len;
    if (end > 0 and status[end - 1] == '\n') end -= 1;
    while (true) {
        var start = end;
        while (start > 0 and status[start - 1] != '\n') start -= 1;
        var line = status[start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (std.mem.startsWith(u8, line, "KB_EXIT=")) {
            const rest = line["KB_EXIT=".len..];
            var n: usize = 0;
            while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
            if (n > 0) return std.fmt.parseInt(i32, rest[0..n], 10) catch null;
        }
        if (start == 0) break;
        end = start - 1;
        if (end == 0) break;
    }
    return null;
}

fn canAccess(path: []const u8, mode: u32) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(fsx.cwd, z.ptr, mode, 0)) == .SUCCESS;
}

fn userName(gpa: Allocator, uid: linux.uid_t) Allocator.Error![]u8 {
    var pw: std.c.passwd = undefined;
    var buf: [4096]u8 = undefined;
    var out: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(uid, &pw, &buf, buf.len, &out) == 0 and out != null) {
        if (pw.name) |nm| {
            const s = std.mem.span(nm);
            if (s.len != 0) return gpa.dupe(u8, s);
        }
    }
    if (envGet("USER")) |u| if (u.len != 0) return gpa.dupe(u8, u);
    return std.fmt.allocPrint(gpa, "uid{d}", .{uid});
}

fn groupList(gpa: Allocator) Allocator.Error![]u32 {
    const nraw = linux.getgroups(0, null);
    const n: usize = if (linux.errno(nraw) == .SUCCESS) nraw else 0;
    const buf = try gpa.alloc(linux.gid_t, n);
    defer gpa.free(buf);
    const n2raw = if (n == 0) 0 else linux.getgroups(n, buf.ptr);
    const n2: usize = if (linux.errno(n2raw) == .SUCCESS) n2raw else 0;
    const primary = linux.getegid();
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, primary);
    for (buf[0..n2]) |g| if (g != primary) try out.append(gpa, g);
    return out.toOwnedSlice(gpa);
}

fn mkdirAll(path: []const u8) sys.Error!void {
    if (path.len == 0) return error.InvalidArgument;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) {
        var end = i;
        while (end < path.len and path[end] != '/') end += 1;
        if (end > i or (end == path.len and i < path.len)) {
            const part = path[0..end];
            if (part.len != 0) {
                var zb: [sys.path_max:0]u8 = undefined;
                const z = try sys.z(&zb, part);
                const rc = linux.mkdirat(fsx.cwd, z.ptr, 0o755);
                const e = linux.errno(rc);
                if (e != .SUCCESS and e != .EXIST) return sys.failErrno(e);
            }
        }
        if (end >= path.len) break;
        i = end + 1;
    }
}

fn privateDir(gpa: Allocator, parent: []const u8) Allocator.Error!Result([]u8) {
    var attempt: usize = 0;
    while (attempt < 64) : (attempt += 1) {
        var rnd: [6]u8 = undefined;
        _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, @as(u32, 0) }) catch {
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a directory in {s}: random", .{parent}) };
        };
        const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        var suffix: [6]u8 = undefined;
        for (&suffix, rnd) |*s, b| s.* = alphabet[b % alphabet.len];
        const path = try std.fmt.allocPrint(gpa, "{s}/kvm-job.{s}", .{ parent, suffix });
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, path) catch {
            gpa.free(path);
            return .{ .err = try gpa.dupe(u8, "runtime directory path holds a NUL") };
        };
        if (sys.call(linux.mkdirat, .{ fsx.cwd, z.ptr, @as(linux.mode_t, 0o700) })) |_| {
            const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |e| {
                eb.removeTree(gpa, path);
                const os = eb.formatOsError(gpa, e) catch {
                    gpa.free(path);
                    return error.OutOfMemory;
                };
                defer gpa.free(os);
                const msg = try std.fmt.allocPrint(gpa, "cannot restrict {s}: {s}", .{ path, os });
                gpa.free(path);
                return .{ .err = msg };
            };
            sys.fchmod(fd, 0o700) catch |e| {
                sys.close(fd);
                eb.removeTree(gpa, path);
                const os = eb.formatOsError(gpa, e) catch {
                    gpa.free(path);
                    return error.OutOfMemory;
                };
                defer gpa.free(os);
                const msg = try std.fmt.allocPrint(gpa, "cannot restrict {s}: {s}", .{ path, os });
                gpa.free(path);
                return .{ .err = msg };
            };
            sys.close(fd);
            return .{ .ok = path };
        } else |e| switch (e) {
            error.Exists => {
                gpa.free(path);
                continue;
            },
            else => {
                const os = eb.formatOsError(gpa, e) catch {
                    gpa.free(path);
                    return error.OutOfMemory;
                };
                defer gpa.free(os);
                const msg = try std.fmt.allocPrint(gpa, "cannot create a directory in {s}: {s}", .{ parent, os });
                gpa.free(path);
                return .{ .err = msg };
            },
        }
    }
    return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a directory in {s}", .{parent}) };
}

fn shellQuote(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    const bare = if (s.len == 0) false else blk: {
        for (s) |c| {
            const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '/' or c == '=' or c == ':' or c == ',' or c == '@' or c == '%' or c == '+';
            if (!ok) break :blk false;
        }
        break :blk true;
    };
    if (bare) return gpa.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(gpa, "'\"'\"'") else try out.append(gpa, c);
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

fn parentPath(path: []const u8) []const u8 {
    if (path.len <= 1) return "/";
    const cut = std.mem.lastIndexOfScalar(u8, path[0 .. path.len - @intFromBool(path[path.len - 1] == '/')], '/') orelse return "/";
    if (cut == 0) return "/";
    return path[0..cut];
}

fn cleanLink(p: []const u8) bool {
    if (p.len == 0 or p[0] != '/') return false;
    if (badPathChar(p)) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return false;
    return true;
}

fn ownInitWords(gpa: Allocator, links: []const []const u8) Allocator.Error!Result([]u8) {
    var words: std.ArrayList(u8) = .empty;
    var words_done = false;
    defer if (!words_done) words.deinit(gpa);
    var view: ?[]const u8 = null;
    for (links) |l| {
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "--guest-link \"{s}\" is not LINK=TARGET", .{l}) };
        };
        const link = l[0..eq];
        const target = l[eq + 1 ..];
        if (!cleanLink(link) or !cleanLink(target)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "--guest-link \"{s}\": both sides must be absolute, without .., spaces, : or ,", .{l}) };
        }
        const parent = parentPath(link);
        if (std.mem.eql(u8, parent, "/")) {
            return .{ .err = try std.fmt.allocPrint(gpa, "--guest-link \"{s}\": the link may not sit in /", .{l}) };
        }
        if (view == null) {
            try words.print(gpa, " kb.view={s}", .{parent});
            view = parent;
        } else if (!std.mem.eql(u8, view.?, parent)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "--guest-link \"{s}\" is outside {s}, the view of the others", .{ l, view.? }) };
        }
        try words.print(gpa, " kb.link={s}:{s}", .{ link, target });
    }
    const owned = try words.toOwnedSlice(gpa);
    words_done = true;
    return .{ .ok = owned };
}

fn openLog(path: []const u8) sys.Error!sys.fd_t {
    // NOFOLLOW refuses a symlink planted at the log path. Truncate a regular
    // file that a previous job already created; O_EXCL would fail that rerun.
    const fd = try sys.openat(fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o644);
    errdefer sys.close(fd);
    try sys.fchmod(fd, 0o644);
    return fd;
}

fn nowUtc(buf: *[20]u8) []const u8 {
    return zc.time.formatRfc3339Utc(buf, zc.time.realtimeSec());
}

const Tm = extern struct {
    sec: i32,
    min: i32,
    hour: i32,
    mday: i32,
    mon: i32,
    year: i32,
    wday: i32,
    yday: i32,
    isdst: i32,
    gmtoff: i64,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(timer: *const i64, result: *Tm) ?*Tm;

fn createLogDir(gpa: Allocator, parent: []const u8) (sys.Error || Allocator.Error)![]u8 {
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const ts = eb.nowTimespec();
        const sec: u64 = if (ts.sec < 0) 0 else @intCast(ts.sec);
        const nsec: u64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
        const path = try std.fmt.allocPrint(gpa, "{s}/kvm-job-logs.{d}.{d}.{d}.{d}", .{
            parent, linux.getpid(), sec, nsec, attempt,
        });
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, path) catch {
            gpa.free(path);
            return error.NameTooLong;
        };
        const rc = linux.mkdirat(fsx.cwd, z.ptr, 0o755);
        const e = linux.errno(rc);
        if (e == .SUCCESS) return path;
        gpa.free(path);
        if (e != .EXIST) return sys.failErrno(e);
    }
    return error.Busy;
}

fn localStamp(buf: *[15]u8) []const u8 {
    var sec = zc.time.realtimeSec();
    var tm: Tm = undefined;
    if (localtime_r(&sec, &tm) == null) {
        const days = @divFloor(sec, 86_400);
        const sod: u64 = @intCast(@mod(sec, 86_400));
        const civil = zc.time.civilFromDays(days);
        const year: i64 = if (civil.year < 0) 0 else civil.year;
        return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}", .{
            year, civil.month, civil.day, sod / 3600, (sod % 3600) / 60, sod % 60,
        }) catch "00000000T000000";
    }
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}", .{
        tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec,
    }) catch "00000000T000000";
}

fn cwdAlloc(gpa: Allocator) Allocator.Error!?[]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const n = linux.readlinkat(fsx.cwd, "/proc/self/cwd", &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return null;
    return try gpa.dupe(u8, buf[0..n]);
}

const Spawned = struct { pid: linux.pid_t };

fn startChild(
    gpa: Allocator,
    exe: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    stdin_null: bool,
    stdout_fd: ?sys.fd_t,
    stderr_fd: ?sys.fd_t,
    lib_path: ?[]const u8,
    qemu_modules: ?[]const u8,
) Allocator.Error!Result(Spawned) {
    var envb = zc.env.Builder.fromEnv(gpa, zc.env.Env.fromEnvp(std.c.environ)) catch return error.OutOfMemory;
    defer envb.deinit();
    if (lib_path) |p| try envb.set("LD_LIBRARY_PATH", p);
    if (qemu_modules) |p| try envb.set("QEMU_MODULE_DIR", p);
    const envp = envb.envp() catch return .{ .err = try gpa.dupe(u8, "invalid environment") };
    const zexe = try gpa.allocSentinel(u8, exe.len, 0);
    defer gpa.free(zexe);
    @memcpy(zexe[0..exe.len], exe);
    const zargv = try gpa.allocSentinel(?[*:0]const u8, argv.len + 1, null);
    defer gpa.free(zargv);
    zargv[0] = zexe.ptr;
    var owned = try gpa.alloc([:0]u8, argv.len);
    var filled: usize = 0;
    defer {
        for (owned[0..filled]) |z| gpa.free(z);
        gpa.free(owned);
    }
    for (argv, 0..) |arg, i| {
        const z = try gpa.allocSentinel(u8, arg.len, 0);
        @memcpy(z[0..arg.len], arg);
        owned[i] = z;
        filled += 1;
        zargv[i + 1] = z.ptr;
    }
    var pipes: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })) != .SUCCESS) {
        return .{ .err = try gpa.dupe(u8, "pipe") };
    }
    const raw = linux.fork();
    if (linux.errno(raw) != .SUCCESS) {
        sys.close(pipes[0]);
        sys.close(pipes[1]);
        return .{ .err = try gpa.dupe(u8, "fork") };
    }
    if (raw == 0) {
        sys.close(pipes[0]);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.TERM)), 0, 0, 0);
        var cb: [sys.path_max:0]u8 = undefined;
        if (sys.z(&cb, cwd)) |z| {
            if (linux.errno(linux.chdir(z.ptr)) != .SUCCESS) {
                var e: i32 = @intCast(@backingInt(linux.errno(linux.chdir(z.ptr))));
                _ = linux.write(pipes[1], std.mem.asBytes(&e), 4);
                linux.exit_group(127);
            }
        } else |_| linux.exit_group(127);
        if (stdin_null) {
            const nfd = linux.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
            if (linux.errno(nfd) == .SUCCESS) _ = linux.dup2(@intCast(nfd), 0);
        }
        if (stdout_fd) |fd| _ = linux.dup2(fd, 1);
        if (stderr_fd) |fd| _ = linux.dup2(fd, 2);
        const rc = linux.execve(zexe.ptr, zargv.ptr, envp);
        var e: i32 = @intCast(@backingInt(linux.errno(rc)));
        _ = linux.write(pipes[1], std.mem.asBytes(&e), 4);
        linux.exit_group(127);
    }
    sys.close(pipes[1]);
    var errbuf: [4]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const n = linux.read(pipes[0], errbuf[got..].ptr, 4 - got);
        const ee = linux.errno(n);
        if (ee == .INTR) continue;
        if (ee != .SUCCESS or n == 0) break;
        got += n;
    }
    sys.close(pipes[0]);
    if (got == 4) {
        const pid: linux.pid_t = @intCast(raw);
        var st: i32 = 0;
        _ = linux.waitpid(pid, &st, 0);
        const code = std.mem.readInt(i32, &errbuf, .little);
        const os = eb.formatErrno(gpa, @fromBackingInt(@intCast(@as(u16, @intCast(code))))) catch return error.OutOfMemory;
        return .{ .err = os };
    }
    return .{ .ok = .{ .pid = @intCast(raw) } };
}

fn reap(pids: []const linux.pid_t) void {
    for (pids) |pid| _ = linux.kill(pid, .KILL);
    const deadline = zc.time.monotonicMs() + 5_000;
    for (pids) |pid| {
        while (zc.time.monotonicMs() < deadline) {
            var st: i32 = 0;
            const wr = linux.waitpid(pid, &st, linux.W.NOHANG);
            const e = linux.errno(wr);
            if (e == .INTR) continue;
            if (e == .SUCCESS and wr == 0) {
                sleepMs(50);
                continue;
            }
            break;
        }
    }
}

fn sleepMs(ms: u64) void {
    var req = linux.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    while (true) {
        var rem: linux.timespec = undefined;
        const rc = linux.nanosleep(&req, &rem);
        if (linux.errno(rc) == .INTR) {
            req = rem;
            continue;
        }
        break;
    }
}

fn childExit(status: i32) i32 {
    const bits: u32 = @bitCast(status);
    if (linux.W.IFEXITED(bits)) return linux.W.EXITSTATUS(bits);
    return 128 + @as(i32, @intCast(@backingInt(linux.W.TERMSIG(bits))));
}

fn runQemu(pid: linux.pid_t, timeout: ?u64) i32 {
    const code = struct {
        fn waitOne(p: linux.pid_t) ?i32 {
            var st: i32 = 0;
            const wr = linux.waitpid(p, &st, linux.W.NOHANG);
            const e = linux.errno(wr);
            if (e == .INTR or (e == .SUCCESS and wr == 0)) return null;
            if (e != .SUCCESS) return 129;
            return childExit(st);
        }
    }.waitOne;
    const Some = timeout orelse {
        while (true) {
            if (code(pid)) |c| return c;
            sleepMs(200);
        }
    };
    const deadline = zc.time.monotonicMs() + @as(i64, @intCast(Some)) * 1000;
    while (zc.time.monotonicMs() < deadline) {
        if (code(pid)) |c| return c;
        sleepMs(200);
    }
    _ = linux.kill(pid, .TERM);
    const grace = zc.time.monotonicMs() + 30_000;
    while (zc.time.monotonicMs() < grace) {
        if (code(pid)) |_| return timed_out;
        sleepMs(200);
    }
    _ = linux.kill(pid, .KILL);
    const kill_deadline = zc.time.monotonicMs() + 5_000;
    while (zc.time.monotonicMs() < kill_deadline) {
        if (code(pid)) |_| return timed_out;
        sleepMs(50);
    }
    return timed_out;
}

fn isSock(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    return st.mode & linux.S.IFMT == linux.S.IFSOCK;
}

/// `exec kvm`.
pub fn run(gpa: Allocator, job: *const KvmJob) i32 {
    const outcome = runSteps(gpa, job) catch |e| {
        eb.logPrint("kvm-job: {s}", .{@errorName(e)});
        return refused;
    };
    switch (outcome) {
        .ok => |rc| return rc,
        .err => |m| {
            defer gpa.free(m);
            say(m);
            return refused;
        },
    }
}

fn runSteps(gpa: Allocator, j: *const KvmJob) Allocator.Error!Result(i32) {
    const runtime_root = j.runtime_root orelse envGet("KB_RUNTIME_ROOT") orelse {
        return .{ .err = try gpa.dupe(u8, "--runtime-root is required") };
    };
    if (runtime_root.len == 0) return .{ .err = try gpa.dupe(u8, "--runtime-root is required") };
    var admit_buf: [77]u8 = undefined;
    const admission = admissionArgument(j.receipt_digest, &admit_buf) orelse {
        return .{ .err = try gpa.dupe(u8, "invalid admission receipt digest") };
    };
    const uid = linux.getuid();
    if (uid == 0) return .{ .err = try gpa.dupe(u8, "run as the unprivileged build user, not root") };
    if (!j.shell and j.job == null) return .{ .err = try gpa.dupe(u8, "no job script given") };
    const cpu_env = envGet("KB_CPU");
    const cpu = j.cpu orelse (if (cpu_env != null and cpu_env.?.len != 0) cpu_env.? else DEFAULT_CPU);
    if (cpuProblem(cpu)) |p| return .{ .err = try gpa.dupe(u8, p) };
    if (!canAccess(j.kvm_device, linux.R_OK | linux.W_OK)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} not accessible; refusing to fall back to TCG", .{j.kvm_device}) };
    }
    const here = switch (try canon(gpa, runtime_root)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(here);
    const root = switch (try canon(gpa, j.root)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(root);
    var ro_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (ro_owned.items) |p| gpa.free(p);
        ro_owned.deinit(gpa);
    }
    for (j.ro) |p| switch (try canon(gpa, p)) {
        .ok => |c| try ro_owned.append(gpa, c),
        .err => |e| return .{ .err = e },
    };
    var ro_view: std.ArrayList([]const u8) = .empty;
    defer ro_view.deinit(gpa);
    for (ro_owned.items) |p| try ro_view.append(gpa, p);
    const ro = try collapseShares(gpa, ro_view.items);
    defer gpa.free(ro);

    var rw_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (rw_owned.items) |p| gpa.free(p);
        rw_owned.deinit(gpa);
    }
    for (j.rw) |p| {
        const c = switch (try canon(gpa, p)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        if (!canAccess(c, linux.W_OK)) {
            const msg = try std.fmt.allocPrint(gpa, "not writable by uid {d}: {s}", .{ uid, c });
            gpa.free(c);
            return .{ .err = msg };
        }
        try rw_owned.append(gpa, c);
    }
    var rw_view: std.ArrayList([]const u8) = .empty;
    defer rw_view.deinit(gpa);
    for (rw_owned.items) |p| try rw_view.append(gpa, p);
    const rw = switch (try collapseRwShares(gpa, rw_view.items)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(rw);

    const home = j.home orelse if (rw.len > 0) rw[0] else "/tmp";
    const cwd_job = j.cwd orelse home;
    var job_path: ?[]u8 = null;
    defer if (job_path) |p| gpa.free(p);
    if (j.job) |p| {
        const c = eb.realpathAlloc(gpa, p) catch return .{ .err = try gpa.dupe(u8, "job script not found") };
        const st = fsx.statAt(fsx.cwd, c, true) catch {
            gpa.free(c);
            return .{ .err = try gpa.dupe(u8, "job script not found") };
        };
        if (!st.isReg()) {
            gpa.free(c);
            return .{ .err = try gpa.dupe(u8, "job script not found") };
        }
        var shares: std.ArrayList([]const u8) = .empty;
        defer shares.deinit(gpa);
        try shares.appendSlice(gpa, rw);
        try shares.appendSlice(gpa, ro);
        if (!visible(c, root, shares.items)) {
            const msg = try std.fmt.allocPrint(gpa, "job script {s} is not inside a shared directory", .{c});
            gpa.free(c);
            return .{ .err = msg };
        }
        job_path = c;
    }

    const logdir = if (j.logdir) |d|
        try gpa.dupe(u8, d)
    else blk: {
        const cwd = (try cwdAlloc(gpa)) orelse return .{ .err = try gpa.dupe(u8, "cannot read the working directory") };
        defer gpa.free(cwd);
        break :blk createLogDir(gpa, cwd) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
                defer gpa.free(os);
                return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a private log directory under {s}: {s}", .{ cwd, os }) };
            },
        };
    };
    if (j.logdir != null) {
        mkdirAll(logdir) catch |e| {
            const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
            defer gpa.free(os);
            const msg = try std.fmt.allocPrint(gpa, "cannot create {s}: {s}", .{ logdir, os });
            gpa.free(logdir);
            return .{ .err = msg };
        };
    }
    const log_st = fsx.statAt(fsx.cwd, logdir, false) catch |e| {
        const os = eb.formatOsError(gpa, e) catch {
            gpa.free(logdir);
            return error.OutOfMemory;
        };
        defer gpa.free(os);
        const msg = try std.fmt.allocPrint(gpa, "cannot use log directory {s}: {s}", .{ logdir, os });
        gpa.free(logdir);
        return .{ .err = msg };
    };
    if (log_st.isLink() or !log_st.isDir()) {
        const msg = try std.fmt.allocPrint(gpa, "log directory {s} is not a real directory", .{logdir});
        gpa.free(logdir);
        return .{ .err = msg };
    }
    const log_real = eb.realpathAlloc(gpa, logdir) catch |e| {
        const os = eb.formatOsError(gpa, e) catch {
            gpa.free(logdir);
            return error.OutOfMemory;
        };
        defer gpa.free(os);
        const msg = try gpa.dupe(u8, os);
        gpa.free(logdir);
        return .{ .err = msg };
    };
    gpa.free(logdir);

    const runtime_parent = envGet("XDG_RUNTIME_DIR") orelse {
        gpa.free(log_real);
        return .{ .err = try gpa.dupe(u8, "XDG_RUNTIME_DIR: Slurm job-local runtime directory required") };
    };
    if (runtime_parent.len == 0) {
        gpa.free(log_real);
        return .{ .err = try gpa.dupe(u8, "XDG_RUNTIME_DIR: Slurm job-local runtime directory required") };
    }
    const rundir = switch (try privateDir(gpa, runtime_parent)) {
        .ok => |p| p,
        .err => |e| {
            gpa.free(log_real);
            return .{ .err = e };
        },
    };
    defer {
        eb.removeTree(gpa, rundir);
        gpa.free(rundir);
    }
    return launch(gpa, j, here, root, ro, rw, home, cwd_job, if (job_path) |p| p else null, log_real, rundir, cpu, admission, uid);
}

fn launch(
    gpa: Allocator,
    j: *const KvmJob,
    here: []const u8,
    root: []const u8,
    ro: []const []const u8,
    rw: []const []const u8,
    home: []const u8,
    cwd_job: []const u8,
    job: ?[]const u8,
    logdir: []const u8,
    rundir: []const u8,
    cpu: []const u8,
    admission: []const u8,
    uid: linux.uid_t,
) Allocator.Error!Result(i32) {
    defer gpa.free(logdir);
    var append: std.ArrayList(u8) = .empty;
    defer append.deinit(gpa);
    try append.print(gpa, "console=ttyS0 panic=-1 quiet loglevel=4 nopv rdinit=/init {s}", .{admission});
    if (j.site_arch) |arch| {
        const c = switch (try canon(gpa, arch)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        defer gpa.free(c);
        if (!std.mem.eql(u8, c, arch)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "the site architecture root {s} is not a physical directory", .{arch}) };
        }
        try append.print(gpa, " kb.arch={s}", .{arch});
    }
    if (j.identity) |id| {
        const c = switch (try canon(gpa, id)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        defer gpa.free(c);
        try append.print(gpa, " kb.identity={s}", .{c});
    }
    var initrd: []u8 = undefined;
    var initrd_owned = false;
    defer if (initrd_owned) gpa.free(initrd);
    if (j.guest_init) |init| {
        if (j.shell) return .{ .err = try gpa.dupe(u8, "--shell needs the runtime's own init, not --guest-init") };
        if (job) |jp| {
            var spec = switch (try guest.readSpec(gpa, jp)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            spec.deinit();
        }
        const words = switch (try ownInitWords(gpa, j.guest_links)) {
            .ok => |w| w,
            .err => |e| return .{ .err = e },
        };
        defer gpa.free(words);
        try append.appendSlice(gpa, words);
        const built = switch (try ownInitramfs(gpa, init, here, rundir)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        initrd = built;
        initrd_owned = true;
    } else {
        if (j.guest_links.len != 0) return .{ .err = try gpa.dupe(u8, "--guest-link needs --guest-init") };
        initrd = try std.fmt.allocPrint(gpa, "{s}/guest/initramfs.img", .{here});
        initrd_owned = true;
    }

    const Share = struct { tag: []u8, dir: []const u8, readonly: bool };
    var shares: std.ArrayList(Share) = .empty;
    defer {
        for (shares.items) |s| gpa.free(s.tag);
        shares.deinit(gpa);
    }
    try shares.append(gpa, .{ .tag = try gpa.dupe(u8, "r0"), .dir = root, .readonly = true });
    var n: usize = 1;
    for (ro) |d| {
        const tag = try std.fmt.allocPrint(gpa, "s{d}", .{n});
        try append.print(gpa, " kb.share={s}:ro:{s}", .{ tag, d });
        try shares.append(gpa, .{ .tag = tag, .dir = d, .readonly = true });
        n += 1;
    }
    for (rw) |d| {
        const tag = try std.fmt.allocPrint(gpa, "s{d}", .{n});
        try append.print(gpa, " kb.share={s}:rw:{s}", .{ tag, d });
        try shares.append(gpa, .{ .tag = tag, .dir = d, .readonly = false });
        n += 1;
    }
    const gid = linux.getgid();
    const groups = try groupList(gpa);
    defer gpa.free(groups);
    var groups_s: std.ArrayList(u8) = .empty;
    defer groups_s.deinit(gpa);
    for (groups, 0..) |g, i| {
        if (i > 0) try groups_s.append(gpa, ',');
        try groups_s.print(gpa, "{d}", .{g});
    }
    const user = try userName(gpa, uid);
    defer gpa.free(user);
    if (badPathChar(user) or badPathChar(home) or badPathChar(cwd_job)) {
        return .{ .err = try gpa.dupe(u8, "refusing kernel command line: user, home, or cwd contains whitespace or a control character") };
    }
    if (job) |jp| if (badPathChar(jp)) {
        return .{ .err = try gpa.dupe(u8, "refusing kernel command line: job path contains whitespace or a control character") };
    };
    try append.print(gpa, " kb.uid={d} kb.gid={d} kb.groups={s} kb.user={s} kb.home={s} kb.cwd={s}", .{
        uid, gid, groups_s.items, user, home, cwd_job,
    });
    if (job) |jp| try append.print(gpa, " kb.job={s}", .{jp});
    if (j.shell) try append.appendSlice(gpa, " kb.shell=1");
    if (append.items.len >= APPEND_LIMIT) {
        var it = std.mem.splitScalar(u8, append.items, ' ');
        while (it.next()) |part| {
            const key = if (std.mem.indexOfScalar(u8, part, '=')) |eq| part[0..eq] else part;
            eb.logPrint("kvm-job: cmdline {d:5} {s}", .{ part.len, key });
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "kernel command line too long ({d} bytes); use fewer/shorter shares", .{append.items.len}) };
    }

    var kids: std.ArrayList(linux.pid_t) = .empty;
    defer {
        reap(kids.items);
        kids.deinit(gpa);
    }
    var devs: std.ArrayList([]u8) = .empty;
    defer {
        for (devs.items) |d| gpa.free(d);
        devs.deinit(gpa);
    }
    const virtio = try std.fmt.allocPrint(gpa, "{s}/libexec/virtiofsd", .{here});
    defer gpa.free(virtio);
    const virtio_real = eb.realpathAlloc(gpa, virtio) catch |e| {
        const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "runtime program {s}: {s}", .{ virtio, os }) };
    };
    defer gpa.free(virtio_real);
    const virtio_dir = parentPath(virtio_real);
    if (std.mem.eql(u8, virtio_dir, "/")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "runtime program {s} has no bundle root", .{virtio_real}) };
    }
    const bundle = parentPath(virtio_dir);
    const lib_path = try std.fmt.allocPrint(gpa, "{s}/lib", .{bundle});
    defer gpa.free(lib_path);

    for (shares.items) |s| {
        const log_path = try std.fmt.allocPrint(gpa, "{s}/virtiofsd-{s}.log", .{ logdir, s.tag });
        defer gpa.free(log_path);
        const log_fd = openLog(log_path) catch |e| {
            const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
            defer gpa.free(os);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ log_path, os }) };
        };
        const err_fd_raw = linux.dup(log_fd);
        const err_fd: sys.fd_t = if (linux.errno(err_fd_raw) == .SUCCESS) @intCast(err_fd_raw) else log_fd;
        var args: std.ArrayList([]u8) = .empty;
        defer {
            for (args.items) |a| gpa.free(a);
            args.deinit(gpa);
        }
        try args.append(gpa, try std.fmt.allocPrint(gpa, "--socket-path={s}.sock", .{s.tag}));
        try args.append(gpa, try std.fmt.allocPrint(gpa, "--shared-dir={s}", .{s.dir}));
        for ([_][]const u8{
            "--sandbox=none",
            "--inode-file-handles=never",
            "--rlimit-nofile=0",
            "--log-level=warn",
            "--posix-acl",
        }) |a| try args.append(gpa, try gpa.dupe(u8, a));
        if (s.readonly) try args.append(gpa, try gpa.dupe(u8, "--readonly"));
        try args.append(gpa, try gpa.dupe(u8, "--cache=never"));
        var views: std.ArrayList([]const u8) = .empty;
        defer views.deinit(gpa);
        for (args.items) |a| try views.append(gpa, a);
        const child = switch (try startChild(gpa, virtio_real, views.items, rundir, true, log_fd, err_fd, lib_path, null)) {
            .ok => |c| c,
            .err => |e| {
                sys.close(log_fd);
                if (err_fd != log_fd) sys.close(err_fd);
                const msg = try std.fmt.allocPrint(gpa, "cannot start virtiofsd for {s}: {s}", .{ s.dir, e });
                gpa.free(e);
                return .{ .err = msg };
            },
        };
        sys.close(log_fd);
        if (err_fd != log_fd) sys.close(err_fd);
        try kids.append(gpa, child.pid);
        const sock = try std.fmt.allocPrint(gpa, "{s}/{s}.sock", .{ rundir, s.tag });
        defer gpa.free(sock);
        var up = false;
        var spin: usize = 0;
        while (spin < 100) : (spin += 1) {
            if (isSock(sock)) {
                up = true;
                break;
            }
            sleepMs(100);
        }
        if (!up) {
            return .{ .err = try std.fmt.allocPrint(gpa, "virtiofsd for {s} did not start (see {s}/virtiofsd-{s}.log)", .{ s.dir, logdir, s.tag }) };
        }
        try devs.append(gpa, try gpa.dupe(u8, "-chardev"));
        try devs.append(gpa, try std.fmt.allocPrint(gpa, "socket,id={s},path={s}.sock", .{ s.tag, s.tag }));
        try devs.append(gpa, try gpa.dupe(u8, "-device"));
        try devs.append(gpa, try std.fmt.allocPrint(gpa, "vhost-user-fs-pci,chardev={s},tag={s}", .{ s.tag, s.tag }));
    }

    const status_path = try std.fmt.allocPrint(gpa, "{s}/status", .{logdir});
    defer gpa.free(status_path);
    const status_fd = openLog(status_path) catch |e| {
        const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ status_path, os }) };
    };
    sys.close(status_fd);

    const qemu_link = try std.fmt.allocPrint(gpa, "{s}/libexec/qemu-kvm", .{here});
    defer gpa.free(qemu_link);
    const qemu_real = eb.realpathAlloc(gpa, qemu_link) catch |e| {
        const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "runtime program {s}: {s}", .{ qemu_link, os }) };
    };
    defer gpa.free(qemu_real);
    const qemu_dir = parentPath(qemu_real);
    if (std.mem.eql(u8, qemu_dir, "/")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "runtime program {s} has no bundle root", .{qemu_real}) };
    }
    const qbundle = parentPath(qemu_dir);
    const qemu_mods = try std.fmt.allocPrint(gpa, "{s}/lib/qemu-modules", .{qbundle});
    defer gpa.free(qemu_mods);
    const kernel = try std.fmt.allocPrint(gpa, "{s}/guest/vmlinuz", .{here});
    defer gpa.free(kernel);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    const literals = [_][]const u8{
        "-name",                                     "kvm-job",
        "-nodefaults",                               "-no-user-config",
        "-display",                                  "none",
        "-no-reboot",                                "-machine",
        "q35,accel=kvm,usb=off,dump-guest-core=off", "-cpu",
    };
    try argv.append(gpa, qemu_link);
    for (literals) |lit| try argv.append(gpa, lit);
    try argv.append(gpa, cpu);
    try argv.append(gpa, "-smp");
    const smp = try std.fmt.allocPrint(gpa, "{d}", .{j.cpus});
    defer gpa.free(smp);
    try argv.append(gpa, smp);
    try argv.append(gpa, "-m");
    const mem = try std.fmt.allocPrint(gpa, "{d}", .{j.mem});
    defer gpa.free(mem);
    try argv.append(gpa, mem);
    try argv.append(gpa, "-object");
    const memobj = try std.fmt.allocPrint(gpa, "memory-backend-memfd,id=mem,size={d}M,share=on", .{j.mem});
    defer gpa.free(memobj);
    try argv.append(gpa, memobj);
    for ([_][]const u8{
        "-numa",
        "node,memdev=mem",
        "-sandbox",
        "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny",
        "-nic",
        "none",
        "-device",
        "virtio-rng-pci",
        "-kernel",
    }) |lit| try argv.append(gpa, lit);
    try argv.append(gpa, kernel);
    try argv.append(gpa, "-initrd");
    try argv.append(gpa, initrd);
    try argv.append(gpa, "-append");
    try argv.append(gpa, append.items);
    var console_owned: ?[]u8 = null;
    defer if (console_owned) |c| gpa.free(c);
    if (j.shell) {
        try argv.append(gpa, "-serial");
        try argv.append(gpa, "mon:stdio");
    } else {
        try argv.append(gpa, "-serial");
        const console = try std.fmt.allocPrint(gpa, "file:{s}/console.log", .{logdir});
        console_owned = console;
        try argv.append(gpa, console);
    }
    try argv.append(gpa, "-serial");
    const status_arg = try std.fmt.allocPrint(gpa, "file:{s}/status", .{logdir});
    defer gpa.free(status_arg);
    try argv.append(gpa, status_arg);
    for (devs.items) |d| try argv.append(gpa, d);

    var quoted: std.ArrayList(u8) = .empty;
    defer quoted.deinit(gpa);
    for (argv.items, 0..) |a, i| {
        if (i > 0) try quoted.append(gpa, ' ');
        const q = try shellQuote(gpa, a);
        defer gpa.free(q);
        try quoted.appendSlice(gpa, q);
    }
    try quoted.append(gpa, '\n');
    const cmdline_path = try std.fmt.allocPrint(gpa, "{s}/qemu-cmdline.txt", .{logdir});
    defer gpa.free(cmdline_path);
    if (try eb.writeAtomic(gpa, cmdline_path, quoted.items)) |msg| {
        defer gpa.free(msg);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot write qemu-cmdline.txt: {s}", .{msg}) };
    }

    var uts: linux.utsname = std.mem.zeroes(linux.utsname);
    const uname_ok = linux.errno(linux.uname(&uts)) == .SUCCESS;
    const host = if (uname_ok) std.mem.sliceTo(&uts.nodename, 0) else "";
    const kernel_rel = if (uname_ok) std.mem.sliceTo(&uts.release, 0) else "";
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(gpa);
    var nowbuf: [20]u8 = undefined;
    try info.print(gpa, "start: {s} host={s} kernel={s} uid={d}\ncpu: {s}\nroot(ro): {s}\n", .{
        nowUtc(&nowbuf), host, kernel_rel, uid, cpu, root,
    });
    for (ro) |d| try info.print(gpa, "ro: {s}\n", .{d});
    for (rw) |d| try info.print(gpa, "rw: {s}\n", .{d});
    if (job) |jp| try info.print(gpa, "job: {s}\n", .{jp}) else try info.appendSlice(gpa, "job: <shell>\n");
    const info_path = try std.fmt.allocPrint(gpa, "{s}/run-info.txt", .{logdir});
    defer gpa.free(info_path);
    if (try eb.writeAtomic(gpa, info_path, info.items)) |msg| {
        defer gpa.free(msg);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot write run-info.txt: {s}", .{msg}) };
    }

    const stderr_path = try std.fmt.allocPrint(gpa, "{s}/qemu-stderr.log", .{logdir});
    defer gpa.free(stderr_path);
    const err_fd = openLog(stderr_path) catch |e| {
        const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ stderr_path, os }) };
    };
    const qlib = try std.fmt.allocPrint(gpa, "{s}/lib", .{qbundle});
    defer gpa.free(qlib);
    const qemu_child = switch (try startChild(gpa, qemu_real, argv.items[1..], rundir, !j.shell, null, err_fd, qlib, qemu_mods)) {
        .ok => |c| c,
        .err => |e| {
            sys.close(err_fd);
            const msg = try std.fmt.allocPrint(gpa, "cannot start QEMU: {s}", .{e});
            gpa.free(e);
            return .{ .err = msg };
        },
    };
    sys.close(err_fd);
    const qrc = runQemu(qemu_child.pid, j.timeout);
    reap(kids.items);
    kids.clearRetainingCapacity();

    const status_bytes = eb.readRegularFile(gpa, status_path, 1 << 20) catch "";
    defer if (status_bytes.len != 0) gpa.free(status_bytes);
    const rc: i32 = if (qrc == timed_out) timed_out else (guestExit(status_bytes) orelse no_status);
    const end_fd = sys.openat(fsx.cwd, info_path, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0) catch |e| {
        const os = eb.formatOsError(gpa, e) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot append to {s}: {s}", .{ info_path, os }) };
    };
    var endbuf: [20]u8 = undefined;
    const end_line = try std.fmt.allocPrint(gpa, "end: {s} qemu_exit={d} job_exit={d}\n", .{ nowUtc(&endbuf), qrc, rc });
    defer gpa.free(end_line);
    sys.writeAll(end_fd, end_line) catch {};
    sys.close(end_fd);
    const qerr = eb.readRegularFile(gpa, stderr_path, 1 << 20) catch "";
    defer if (qerr.len != 0) gpa.free(qerr);
    var lit = std.mem.splitScalar(u8, qerr, '\n');
    while (lit.next()) |line| {
        if (line.len == 0) continue;
        eb.logPrint("qemu: {s}", .{line});
    }
    eb.logPrint("kvm-job: exit {d} (logs: {s})", .{ rc, logdir });
    return .{ .ok = rc };
}

fn ownInitramfs(gpa: Allocator, init: []const u8, here: []const u8, rundir: []const u8) Allocator.Error!Result([]u8) {
    const bytes = eb.readRegularFile(gpa, init, 256 * 1024 * 1024) catch |e| {
        const os = if (e == error.OutOfMemory) return error.OutOfMemory else eb.formatOsError(gpa, sys.asError(e) orelse error.Unexpected) catch return error.OutOfMemory;
        defer gpa.free(os);
        return .{ .err = try std.fmt.allocPrint(gpa, "--guest-init {s}: {s}", .{ init, os }) };
    };
    defer gpa.free(bytes);
    if (!guest.staticElf(bytes)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "--guest-init {s} is not a static 64-bit ELF; the guest has no loader", .{init}) };
    }
    const mod_dir = try std.fmt.allocPrint(gpa, "{s}/guest/modules", .{here});
    defer gpa.free(mod_dir);
    const mods = switch (try guest.runtimeModules(gpa, mod_dir)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    defer {
        for (mods) |m| m.deinit(gpa);
        gpa.free(mods);
    }
    const views = try gpa.alloc(guest.Module, mods.len);
    defer gpa.free(views);
    for (mods, 0..) |m, i| views[i] = .{ .name = m.name, .data = m.data };
    const image = try guest.initramfs(gpa, bytes, views);
    defer gpa.free(image);
    const path = try std.fmt.allocPrint(gpa, "{s}/initramfs.cpio", .{rundir});
    errdefer gpa.free(path);
    if (try eb.writeAtomic(gpa, path, image)) |msg| {
        defer gpa.free(msg);
        const err = try std.fmt.allocPrint(gpa, "cannot write {s}: {s}", .{ path, msg });
        gpa.free(path);
        return .{ .err = err };
    }
    return .{ .ok = path };
}

fn takeArg(args: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* >= args.len) return null;
    const a = args[i.*];
    i.* += 1;
    return a;
}

/// Parse `exec kvm` arguments (the words after `kvm`) and run the guest.
pub fn main(gpa: Allocator, args: []const []const u8) i32 {
    var job = KvmJob{};
    var ro: std.ArrayList([]const u8) = .empty;
    defer ro.deinit(gpa);
    var rw: std.ArrayList([]const u8) = .empty;
    defer rw.deinit(gpa);
    var links: std.ArrayList([]const u8) = .empty;
    defer links.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) {
        const a = args[i];
        i += 1;
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            eb.logLine("usage: eb-pipeline exec kvm [--runtime-root DIR] [--receipt-digest HEX] [--root DIR] [--ro DIR] [--rw DIR] [--cpus N] [--mem MIB] [--cpu MODEL] [--home DIR] [--cwd DIR] [--logdir DIR] [--timeout SEC] [--site-arch DIR] [--identity DIR] [--kvm-device PATH] [--shell] [--guest-init ELF] [--guest-link LINK=TARGET] [JOB]");
            return 0;
        }
        const pair = std.mem.indexOfScalar(u8, a, '=');
        const name = if (pair) |eq| a[0..eq] else a;
        const inline_val = if (pair) |eq| a[eq + 1 ..] else null;
        if (std.mem.eql(u8, name, "--shell")) {
            job.shell = true;
            continue;
        }
        const needs = std.mem.eql(u8, name, "--runtime-root") or std.mem.eql(u8, name, "--receipt-digest") or std.mem.eql(u8, name, "--root") or std.mem.eql(u8, name, "--ro") or std.mem.eql(u8, name, "--rw") or std.mem.eql(u8, name, "--cpus") or std.mem.eql(u8, name, "--mem") or std.mem.eql(u8, name, "--cpu") or std.mem.eql(u8, name, "--home") or std.mem.eql(u8, name, "--cwd") or std.mem.eql(u8, name, "--logdir") or std.mem.eql(u8, name, "--timeout") or std.mem.eql(u8, name, "--site-arch") or std.mem.eql(u8, name, "--identity") or std.mem.eql(u8, name, "--kvm-device") or std.mem.eql(u8, name, "--guest-init") or std.mem.eql(u8, name, "--guest-link");
        if (needs) {
            const val = inline_val orelse takeArg(args, &i) orelse {
                eb.logPrint("kvm-job: a value is required for '{s}' but none was supplied", .{name});
                return refused;
            };
            if (std.mem.eql(u8, name, "--runtime-root")) job.runtime_root = val else if (std.mem.eql(u8, name, "--receipt-digest")) job.receipt_digest = val else if (std.mem.eql(u8, name, "--root")) job.root = val else if (std.mem.eql(u8, name, "--ro")) ro.append(gpa, val) catch return refused else if (std.mem.eql(u8, name, "--rw")) rw.append(gpa, val) catch return refused else if (std.mem.eql(u8, name, "--cpus")) job.cpus = std.fmt.parseInt(u32, val, 10) catch {
                eb.logPrint("kvm-job: invalid value '{s}' for '--cpus'", .{val});
                return refused;
            } else if (std.mem.eql(u8, name, "--mem")) job.mem = std.fmt.parseInt(u64, val, 10) catch {
                eb.logPrint("kvm-job: invalid value '{s}' for '--mem'", .{val});
                return refused;
            } else if (std.mem.eql(u8, name, "--cpu")) job.cpu = val else if (std.mem.eql(u8, name, "--home")) job.home = val else if (std.mem.eql(u8, name, "--cwd")) job.cwd = val else if (std.mem.eql(u8, name, "--logdir")) job.logdir = val else if (std.mem.eql(u8, name, "--timeout")) job.timeout = std.fmt.parseInt(u64, val, 10) catch {
                eb.logPrint("kvm-job: invalid value '{s}' for '--timeout'", .{val});
                return refused;
            } else if (std.mem.eql(u8, name, "--site-arch")) job.site_arch = val else if (std.mem.eql(u8, name, "--identity")) job.identity = val else if (std.mem.eql(u8, name, "--kvm-device")) job.kvm_device = val else if (std.mem.eql(u8, name, "--guest-init")) job.guest_init = val else if (std.mem.eql(u8, name, "--guest-link")) links.append(gpa, val) catch return refused;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-")) {
            eb.logPrint("kvm-job: unexpected argument '{s}'", .{a});
            return refused;
        }
        if (job.job != null) {
            eb.logPrint("kvm-job: unexpected argument '{s}'", .{a});
            return refused;
        }
        job.job = a;
    }
    job.ro = ro.items;
    job.rw = rw.items;
    job.guest_links = links.items;
    return run(gpa, &job);
}

test "the cpu model is enforced and never a passthrough" {
    try std.testing.expect(cpuProblem(DEFAULT_CPU) == null);
    try std.testing.expect(cpuProblem("Icelake-Server-v7") != null);
    try std.testing.expect(cpuProblem("Icelake-Server-v7,enforced") != null);
    try std.testing.expect(cpuProblem("host,enforce") != null);
    try std.testing.expect(cpuProblem("max,enforce") != null);
    try std.testing.expect(cpuProblem("enforce") == null);
}

test "the admission argument takes a lowercase sha256 only" {
    var buf: [77]u8 = undefined;
    const d = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const got = admissionArgument(d, &buf).?;
    try std.testing.expectEqualStrings("kb.admission=" ++ d, got);
    try std.testing.expect(admissionArgument("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", &buf) == null);
    try std.testing.expect(admissionArgument("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &buf) == null);
    try std.testing.expect(admissionArgument("", &buf) == null);
}

test "the guest exit is the last status line" {
    try std.testing.expectEqual(@as(?i32, 0), guestExit("boot\nKB_EXIT=3\nKB_EXIT=0 done\n"));
    try std.testing.expectEqual(@as(?i32, 120), guestExit("KB_EXIT=120\r\n"));
    try std.testing.expect(guestExit("KB_EXIT=\nnothing\n") == null);
}

test "a path is visible inside a share or under the host root" {
    const shares = [_][]const u8{"/a/b"};
    try std.testing.expect(visible("/a/b/c", "/x", &shares));
    try std.testing.expect(!visible("/a/bc", "/x", &shares));
    try std.testing.expect(visible("/q", "/", &shares));
}

test "a share inside another is dropped and the order is kept" {
    const gpa = std.testing.allocator;
    const dirs = [_][]const u8{ "/a/b/job-1", "/a/bc", "/a/b", "/a/b/job-2", "/a/bc" };
    const got = try collapseShares(gpa, &dirs);
    defer gpa.free(got);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("/a/bc", got[0]);
    try std.testing.expectEqualStrings("/a/b", got[1]);
}

test "a writable share cannot be an ancestor of the first share" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{ "/a/prefix", "/b/logs", "/a" };
    switch (try collapseRwShares(gpa, &bad)) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "ancestor") != null);
        },
        .ok => |s| {
            gpa.free(s);
            return error.UnexpectedSuccess;
        },
    }
    const kept_in = [_][]const u8{ "/a/prefix", "/a/prefix/sub", "/b/logs", "/a/prefix2", "/c/work" };
    const kept = switch (try collapseRwShares(gpa, &kept_in)) {
        .ok => |s| s,
        .err => |e| {
            gpa.free(e);
            return error.Collapse;
        },
    };
    defer gpa.free(kept);
    const expect = [_][]const u8{ "/a/prefix", "/b/logs", "/a/prefix2", "/c/work" };
    try std.testing.expectEqualSlices([]const u8, &expect, kept);
}

test "a share with a separator in its path is refused" {
    const gpa = std.testing.allocator;
    var rnd: [4]u8 = undefined;
    _ = try sys.call(linux.getrandom, .{ &rnd, rnd.len, @as(u32, 0) });
    const dir = try std.fmt.allocPrint(gpa, "/tmp/eb-kvm-{d}-{x}", .{ linux.getpid(), std.mem.readInt(u32, &rnd, .little) });
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, dir)).ptr, @as(linux.mode_t, 0o700) });
    const real = try eb.realpathAlloc(gpa, dir);
    defer gpa.free(real);
    const bad = try std.fmt.allocPrint(gpa, "{s}/a,b", .{real});
    defer gpa.free(bad);
    var bb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&bb, bad)).ptr, @as(linux.mode_t, 0o700) });
    switch (try canon(gpa, bad)) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "unsupported character") != null);
        },
        .ok => |p| {
            gpa.free(p);
            return error.UnexpectedSuccess;
        },
    }
    const missing = try std.fmt.allocPrint(gpa, "{s}/missing", .{real});
    defer gpa.free(missing);
    switch (try canon(gpa, missing)) {
        .err => |e| gpa.free(e),
        .ok => |p| {
            gpa.free(p);
            return error.UnexpectedSuccess;
        },
    }
    switch (try canon(gpa, real)) {
        .ok => |p| gpa.free(p),
        .err => |e| {
            gpa.free(e);
            return error.Canon;
        },
    }
}

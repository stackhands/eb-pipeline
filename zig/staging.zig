//! Staged source downloads for the sources phase, guarded by POSIX record
//! locks (`F_SETLK`) so cluster filesystems clean up crashed runs cleanly
//! (parity port of `src/staging.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const STAGING_DIR = ".eb-pipeline-staging";

fn tryLock(fd: zc.sys.fd_t) zc.sys.Error!void {
    var fl: linux.Flock = std.mem.zeroes(linux.Flock);
    fl.type = linux.F.WRLCK;
    fl.whence = linux.SEEK.SET;
    fl.start = 0;
    fl.len = 0;
    fl.pid = 0;
    _ = try zc.sys.call(linux.fcntl, .{ fd, linux.F.SETLK, @intFromPtr(&fl) });
}

fn collect(a: Allocator, parent: []const u8, notes: *std.ArrayList([]u8)) void {
    const names = eb.listDirNames(a, parent) catch return;
    for (names) |name| {
        if (!std.mem.endsWith(u8, name, ".lock")) continue;
        const stem = name[0 .. name.len - 5];
        const lock_path = std.fs.path.join(a, &.{ parent, name }) catch continue;
        const st = zc.fsx.statAt(zc.fsx.cwd, lock_path, false) catch continue;
        if (!st.isReg()) continue;

        const fd = zc.sys.openat(zc.fsx.cwd, lock_path, .{
            .ACCMODE = .RDWR,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0) catch continue;
        defer zc.sys.close(fd);

        tryLock(fd) catch continue;

        const dir_path = std.fs.path.join(a, &.{ parent, stem }) catch continue;
        eb.removeTree(a, dir_path);
        zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
        const note = std.fmt.allocPrint(a, "removed {s}: the staging directory of a run that ended without removing it", .{dir_path}) catch continue;
        notes.append(a, note) catch {};
    }
}

pub const Staging = struct {
    root: []u8,
    dir: []u8,
    lock_path: []u8,
    lock_fd: zc.sys.fd_t,

    pub const OpenResult = union(enum) {
        ok: struct { staging: Staging, notes: [][]u8 },
        err: []u8,
    };

    pub fn open(a: Allocator, root: []const u8) !OpenResult {
        const parent = try std.fs.path.join(a, &.{ root, STAGING_DIR });
        native_exec.mkdirAllNative(a, parent) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ parent, detail }) };
        };

        var notes: std.ArrayList([]u8) = .empty;
        collect(a, parent, &notes);

        const ts = eb.nowTimespec();
        const nanos: u128 = if (ts.sec < 0) 0 else @as(u128, @intCast(ts.sec)) * 1_000_000_000 + @as(u128, @intCast(ts.nsec));
        const name = try std.fmt.allocPrint(a, "{d}-{d}", .{ linux.getpid(), nanos });
        const lock_path = try std.fs.path.join(a, &.{ parent, try std.fmt.allocPrint(a, "{s}.lock", .{name}) });

        const fd = zc.sys.openat(zc.fsx.cwd, lock_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ lock_path, try eb.formatOsError(a, err) }) };
        };
        tryLock(fd) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, try eb.formatOsError(a, err) }) };
        };

        const dir_path = try std.fs.path.join(a, &.{ parent, name });
        var zbuf: [zc.sys.path_max:0]u8 = undefined;
        const zp = zc.sys.z(&zbuf, dir_path) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir_path, try eb.formatOsError(a, err) }) };
        };
        _ = zc.sys.call(linux.mkdirat, .{ zc.fsx.cwd, zp.ptr, @as(linux.mode_t, 0o777) }) catch |err| {
            zc.sys.close(fd);
            zc.sys.unlinkat(zc.fsx.cwd, lock_path, 0) catch {};
            return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir_path, try eb.formatOsError(a, err) }) };
        };

        return .{ .ok = .{
            .staging = .{
                .root = try a.dupe(u8, root),
                .dir = dir_path,
                .lock_path = lock_path,
                .lock_fd = fd,
            },
            .notes = try notes.toOwnedSlice(a),
        } };
    }

    pub fn searchPath(self: *const Staging, a: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, self.dir);
        for (paths) |p| {
            try out.append(a, ':');
            try out.appendSlice(a, p);
        }
        return out.toOwnedSlice(a);
    }

    pub fn promote(self: *const Staging, a: Allocator) !union(enum) { ok: usize, err: []u8 } {
        var moved: usize = 0;
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(a, self.dir);

        while (dirs.items.len > 0) {
            const d = dirs.pop().?;
            const names = eb.listDirNames(a, d) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ d, detail }) };
            };
            for (names) |name| {
                const full = try std.fs.path.join(a, &.{ d, name });
                const st = zc.fsx.statAt(zc.fsx.cwd, full, false) catch |err| {
                    return .{ .err = try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ full, try eb.formatOsError(a, err) }) };
                };
                if (st.isDir()) {
                    try dirs.append(a, full);
                    continue;
                }
                if (!st.isReg()) continue;
                const rel = std.mem.trimStart(u8, full[self.dir.len..], "/");
                const dest = try std.fs.path.join(a, &.{ self.root, rel });
                if (std.fs.path.dirname(dest)) |p| {
                    native_exec.mkdirAllNative(a, p) catch |err| {
                        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                        return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ p, detail }) };
                    };
                }
                var zfrom: [zc.sys.path_max:0]u8 = undefined;
                var zto: [zc.sys.path_max:0]u8 = undefined;
                const zf = zc.sys.z(&zfrom, full) catch |err| return .{ .err = try eb.formatOsError(a, err) };
                const zt = zc.sys.z(&zto, dest) catch |err| return .{ .err = try eb.formatOsError(a, err) };
                _ = zc.sys.call(linux.renameat, .{ zc.fsx.cwd, zf.ptr, zc.fsx.cwd, zt.ptr }) catch |err| {
                    return .{ .err = try std.fmt.allocPrint(a, "cannot move {s} to {s}: {s}", .{ full, dest, try eb.formatOsError(a, err) }) };
                };
                moved += 1;
            }
        }
        if (try self.clear(a)) |err_msg| return .{ .err = err_msg };
        return .{ .ok = moved };
    }

    pub fn clear(self: *const Staging, a: Allocator) !?[]u8 {
        eb.removeTree(a, self.dir);
        native_exec.mkdirAllNative(a, self.dir) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return try std.fmt.allocPrint(a, "cannot empty {s}: {s}", .{ self.dir, detail });
        };
        return null;
    }

    pub fn close(self: *const Staging, a: Allocator) void {
        eb.removeTree(a, self.dir);
        zc.sys.unlinkat(zc.fsx.cwd, self.lock_path, 0) catch {};
        zc.sys.close(self.lock_fd);
    }
};

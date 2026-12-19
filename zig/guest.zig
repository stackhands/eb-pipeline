//! Inside an `exec kvm` guest: the initramfs, PID 1, and the job spec the
//! build user runs. No shell runs at any step.
//!
//! `initramfs` is the uncompressed newc cpio archive `guest.rs` writes
//! (`070701` magic). `initramfsGzip` is that archive wrapped with
//! `std.compress.flate.Compress` gzip, for a kernel that wants a compressed
//! image. `exec kvm` boots the uncompressed archive, matching the Rust host.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const sys = zc.sys;
const fsx = zc.fsx;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Status when the guest fails before the job runs.
pub const GUEST_INIT: i32 = 120;
/// Status when the job's working directory cannot be entered.
pub const NO_CWD: i32 = 121;
/// Status when the job's program cannot be started.
pub const NO_EXEC: i32 = 127;
/// `exit::REFUSED`: a job spec that does not parse.
pub const REFUSED: i32 = 78;

const schema_name = "eb-pipeline-guest-job-1";
const newroot = "/newroot";
const module_order = "lib/modules/order";
const job_limit: usize = 16 * 1024 * 1024;

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, err: []u8 };
}

fn refuse(gpa: Allocator, code: []const u8) Allocator.Error![]u8 {
    return gpa.dupe(u8, code);
}

fn say(msg: []const u8) void {
    eb.logPrint("guest: {s}", .{msg});
}

fn osText(gpa: Allocator, err: sys.Error) []u8 {
    return eb.formatOsError(gpa, err) catch gpa.dupe(u8, "os error") catch return "";
}

// ---------------------------------------------------------------- initramfs

fn pad4(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    while (out.items.len % 4 != 0) try out.append(gpa, 0);
}

fn cpioEntry(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    ino: u32,
    name: []const u8,
    mode: u32,
    rmaj: u32,
    rmin: u32,
    data: []const u8,
) Allocator.Error!void {
    var hdr: [128]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "070701{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}", .{
        ino, mode, @as(u32, 0), @as(u32, 0), @as(u32, 1), @as(u32, 0), data.len, @as(u32, 0), @as(u32, 0), rmaj, rmin, name.len + 1, @as(u32, 0),
    }) catch unreachable;
    try out.appendSlice(gpa, h);
    try out.appendSlice(gpa, name);
    try out.append(gpa, 0);
    try pad4(gpa, out);
    try out.appendSlice(gpa, data);
    try pad4(gpa, out);
}

pub const Module = struct { name: []const u8, data: []const u8 };

/// Newc initramfs: `/init`, the console node, mount points, and modules.
pub fn initramfs(gpa: Allocator, init: []const u8, modules: []const Module) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var ino: u32 = 1;
    const dirs = [_][]const u8{ ".", "dev", "proc", "sys", "newroot", "lib", "lib/modules" };
    for (dirs) |dir| {
        ino += 1;
        try cpioEntry(gpa, &out, ino, dir, 0o040755, 0, 0, &.{});
    }
    ino += 1;
    try cpioEntry(gpa, &out, ino, "dev/console", 0o020600, 5, 1, &.{});
    ino += 1;
    try cpioEntry(gpa, &out, ino, "init", 0o100755, 0, 0, init);
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(gpa);
    for (modules) |mod| {
        ino += 1;
        const path = try std.fmt.allocPrint(gpa, "lib/modules/{s}", .{mod.name});
        defer gpa.free(path);
        try cpioEntry(gpa, &out, ino, path, 0o100644, 0, 0, mod.data);
        try order.appendSlice(gpa, mod.name);
        try order.append(gpa, '\n');
    }
    ino += 1;
    try cpioEntry(gpa, &out, ino, module_order, 0o100644, 0, 0, order.items);
    try cpioEntry(gpa, &out, 0, "TRAILER!!!", 0, 0, 0, &.{});
    return out.toOwnedSlice(gpa);
}

/// Gzip of `initramfs`, gzip wrapper of `std.compress.flate.Compress`.
pub fn initramfsGzip(gpa: Allocator, init: []const u8, modules: []const Module) Allocator.Error![]u8 {
    const raw = try initramfs(gpa, init, modules);
    defer gpa.free(raw);
    return gzipBytes(gpa, raw);
}

fn gzipBytes(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, raw.len + 64);
    errdefer aw.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var comp = flate.Compress.init(&aw.writer, window, .gzip, .default) catch return error.OutOfMemory;
    comp.writer.writeAll(raw) catch return error.OutOfMemory;
    comp.finish() catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub const OwnedModule = struct {
    name: []u8,
    data: []u8,

    pub fn deinit(self: OwnedModule, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.data);
    }
};

fn ioAt(gpa: Allocator, path: []const u8, err: anyerror) Allocator.Error![]u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.StreamTooLong) return std.fmt.allocPrint(gpa, "{s}: file exceeds size limit", .{path});
    const se = sys.asError(err) orelse return std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, @errorName(err) });
    const os = try eb.formatOsError(gpa, se);
    defer gpa.free(os);
    return std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, os });
}

fn lessKo(_: void, a: []u8, b: []u8) bool {
    const af = !std.mem.eql(u8, a, "fuse.ko");
    const bf = !std.mem.eql(u8, b, "fuse.ko");
    if (af != bf) return !af and bf;
    return std.mem.order(u8, a, b) == .lt;
}

/// Kernel modules of `dir` (`guest/modules`). `order` names them when present.
pub fn runtimeModules(gpa: Allocator, dir: []const u8) Allocator.Error!Result([]OwnedModule) {
    const order_path = try std.fmt.allocPrint(gpa, "{s}/order", .{dir});
    defer gpa.free(order_path);
    const order_bytes: ?[]u8 = eb.readRegularFile(gpa, order_path, job_limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => null,
        else => return .{ .err = try ioAt(gpa, order_path, e) },
    };
    defer if (order_bytes) |b| gpa.free(b);

    var names: std.ArrayList([]u8) = .empty;
    var moved: usize = 0;
    defer {
        for (names.items[moved..]) |n| gpa.free(n);
        names.deinit(gpa);
    }
    if (order_bytes) |text| {
        if (!std.unicode.utf8ValidateSlice(text)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: invalid utf-8", .{order_path}) };
        }
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            try names.append(gpa, try gpa.dupe(u8, line));
        }
    } else {
        const fd = fsx.openDir(fsx.cwd, dir, false) catch |e| switch (e) {
            error.NotFound => return .{ .ok = try gpa.alloc(OwnedModule, 0) },
            else => return .{ .err = try ioAt(gpa, dir, e) },
        };
        defer sys.close(fd);
        var it = try fsx.DirIter.init(gpa, fd);
        defer it.deinit(gpa);
        while (it.next() catch |e| return .{ .err = try ioAt(gpa, dir, e) }) |ent| {
            if (!std.mem.endsWith(u8, ent.name, ".ko")) continue;
            try names.append(gpa, try gpa.dupe(u8, ent.name));
        }
        std.mem.sort([]u8, names.items, {}, lessKo);
    }

    var out: std.ArrayList(OwnedModule) = .empty;
    var released = false;
    defer if (!released) {
        for (out.items) |m| m.deinit(gpa);
        out.deinit(gpa);
    };
    for (names.items) |n| {
        if (std.mem.indexOfScalar(u8, n, '/') != null or !std.mem.endsWith(u8, n, ".ko")) {
            const msg = try std.fmt.allocPrint(gpa, "module name \"{s}\" in {s} is not a file name", .{ n, dir });
            return .{ .err = msg };
        }
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, n });
        defer gpa.free(path);
        const data = eb.readRegularFile(gpa, path, maxFile()) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .err = try ioAt(gpa, path, e) },
        };
        try out.append(gpa, .{ .name = n, .data = data });
        moved += 1;
    }
    const owned = try out.toOwnedSlice(gpa);
    released = true;
    return .{ .ok = owned };
}

fn maxFile() usize {
    return 128 * 1024 * 1024;
}

/// True when `b` is a 64-bit little-endian ELF with no program interpreter.
pub fn staticElf(b: []const u8) bool {
    if (b.len < 64 or !std.mem.eql(u8, b[0..4], "\x7fELF") or b[4] != 2 or b[5] != 1) return false;
    const phoff64 = std.mem.readInt(u64, b[32..40], .little);
    const phoff = std.math.cast(usize, phoff64) orelse return false;
    const size: usize = std.mem.readInt(u16, b[54..56], .little);
    const count: usize = std.mem.readInt(u16, b[56..58], .little);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const off = phoff +| (i *| size);
        const end = off +| 4;
        if (end < off or end > b.len) return false;
        const ptype = std.mem.readInt(u32, b[off..][0..4], .little);
        if (ptype == 3) return false;
    }
    return true;
}

// ---------------------------------------------------------------- job spec

pub const JobSpec = struct {
    arena: std.heap.ArenaAllocator,
    schema: []const u8 = "",
    env: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    checks: []const []const []const u8 = &.{},
    mkdirs: []const []const u8 = &.{},
    cwd: []const u8 = "",
    argv: []const []const u8 = &.{},

    pub fn deinit(self: *JobSpec) void {
        self.arena.deinit();
    }
};

fn failSpec(spec: *JobSpec, armed: *bool, msg: []u8) Result(JobSpec) {
    armed.* = false;
    spec.deinit();
    return .{ .err = msg };
}

/// Read and check a job spec.
pub fn readSpec(gpa: Allocator, path: []const u8) Allocator.Error!Result(JobSpec) {
    var spec = JobSpec{ .arena = std.heap.ArenaAllocator.init(gpa) };
    var armed = true;
    errdefer if (armed) spec.deinit();
    const text = eb.readRegularFile(gpa, path, job_limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try ioAt(gpa, path, e);
            return failSpec(&spec, &armed, msg);
        },
    };
    defer gpa.free(text);
    if (!std.unicode.utf8ValidateSlice(text)) {
        const msg = try std.fmt.allocPrint(gpa, "{s}: invalid utf-8", .{path});
        return failSpec(&spec, &armed, msg);
    }
    const a = spec.arena.allocator();
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{
        .duplicate_field_behavior = .@"error",
    }) catch {
        const msg = try std.fmt.allocPrint(gpa, "{s}: invalid JSON", .{path});
        return failSpec(&spec, &armed, msg);
    };
    if (v != .object) {
        const msg = try std.fmt.allocPrint(gpa, "{s}: invalid type: expected a map", .{path});
        return failSpec(&spec, &armed, msg);
    }
    var it = v.object.iterator();
    while (it.next()) |ent| {
        const k = ent.key_ptr.*;
        const known = std.mem.eql(u8, k, "schema") or std.mem.eql(u8, k, "env") or std.mem.eql(u8, k, "checks") or std.mem.eql(u8, k, "mkdirs") or std.mem.eql(u8, k, "cwd") or std.mem.eql(u8, k, "argv");
        if (!known) {
            const msg = try std.fmt.allocPrint(gpa, "{s}: unknown field `{s}`, expected schema, env, checks, mkdirs, cwd, argv", .{ path, k });
            return failSpec(&spec, &armed, msg);
        }
    }
    const schema_v = v.object.get("schema") orelse {
        const msg = try std.fmt.allocPrint(gpa, "{s}: missing field `schema`", .{path});
        return failSpec(&spec, &armed, msg);
    };
    if (schema_v != .string) {
        const msg = try std.fmt.allocPrint(gpa, "{s}: invalid type for schema", .{path});
        return failSpec(&spec, &armed, msg);
    }
    if (!std.mem.eql(u8, schema_v.string, schema_name)) {
        const msg = try std.fmt.allocPrint(gpa, "{s}: schema \"{s}\", not {s}", .{ path, schema_v.string, schema_name });
        return failSpec(&spec, &armed, msg);
    }
    const cwd_v = v.object.get("cwd") orelse {
        const msg = try std.fmt.allocPrint(gpa, "{s}: missing field `cwd`", .{path});
        return failSpec(&spec, &armed, msg);
    };
    const argv_v = v.object.get("argv") orelse {
        const msg = try std.fmt.allocPrint(gpa, "{s}: missing field `argv`", .{path});
        return failSpec(&spec, &armed, msg);
    };
    if (cwd_v != .string or argv_v != .array) {
        const msg = try std.fmt.allocPrint(gpa, "{s}: invalid type", .{path});
        return failSpec(&spec, &armed, msg);
    }
    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(gpa);
    for (argv_v.array.items) |item| {
        if (item != .string) {
            const msg = try refuse(gpa, "the job argv must start with an absolute program");
            return failSpec(&spec, &armed, msg);
        }
        try argv_list.append(gpa, item.string);
    }
    if (argv_list.items.len == 0 or argv_list.items[0].len == 0 or argv_list.items[0][0] != '/') {
        const msg = try refuse(gpa, "the job argv must start with an absolute program");
        return failSpec(&spec, &armed, msg);
    }
    var checks: std.ArrayList([]const []const u8) = .empty;
    defer checks.deinit(gpa);
    if (v.object.get("checks")) |cv| {
        if (cv != .array) {
            const msg = try refuse(gpa, "each check must start with an absolute program");
            return failSpec(&spec, &armed, msg);
        }
        for (cv.array.items) |row| {
            if (row != .array) {
                const msg = try refuse(gpa, "each check must start with an absolute program");
                return failSpec(&spec, &armed, msg);
            }
            const one = try a.alloc([]const u8, row.array.items.len);
            for (row.array.items, 0..) |item, i| {
                if (item != .string) {
                    const msg = try refuse(gpa, "each check must start with an absolute program");
                    return failSpec(&spec, &armed, msg);
                }
                one[i] = item.string;
            }
            if (one.len == 0 or one[0].len == 0 or one[0][0] != '/') {
                const msg = try refuse(gpa, "each check must start with an absolute program");
                return failSpec(&spec, &armed, msg);
            }
            try checks.append(gpa, one);
        }
    }
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(gpa);
    if (v.object.get("mkdirs")) |mv| {
        if (mv != .array) {
            const msg = try refuse(gpa, "the working directory and the directories must be absolute");
            return failSpec(&spec, &armed, msg);
        }
        for (mv.array.items) |item| {
            if (item != .string or item.string.len == 0 or item.string[0] != '/') {
                const msg = try refuse(gpa, "the working directory and the directories must be absolute");
                return failSpec(&spec, &armed, msg);
            }
            try dirs.append(gpa, item.string);
        }
    }
    if (cwd_v.string.len == 0 or cwd_v.string[0] != '/') {
        const msg = try refuse(gpa, "the working directory and the directories must be absolute");
        return failSpec(&spec, &armed, msg);
    }
    if (v.object.get("env")) |ev| {
        if (ev != .object) {
            const msg = try refuse(gpa, "an environment name is empty or holds = or NUL");
            return failSpec(&spec, &armed, msg);
        }
        var eit = ev.object.iterator();
        while (eit.next()) |ent| {
            const k = ent.key_ptr.*;
            if (k.len == 0 or std.mem.indexOfScalar(u8, k, '=') != null or std.mem.indexOfScalar(u8, k, 0) != null) {
                const msg = try refuse(gpa, "an environment name is empty or holds = or NUL");
                return failSpec(&spec, &armed, msg);
            }
            if (ent.value_ptr.* != .string) {
                const msg = try refuse(gpa, "an environment name is empty or holds = or NUL");
                return failSpec(&spec, &armed, msg);
            }
            try spec.env.put(a, k, ent.value_ptr.string);
        }
    }
    spec.schema = schema_v.string;
    spec.cwd = cwd_v.string;
    spec.argv = try a.dupe([]const u8, argv_list.items);
    spec.checks = try a.dupe([]const []const u8, checks.items);
    spec.mkdirs = try a.dupe([]const u8, dirs.items);
    armed = false;
    return .{ .ok = spec };
}

const Spawned = union(enum) { exit: u8, signal: u32, start: linux.E };

fn dupeZ(gpa: Allocator, s: []const u8) (Allocator.Error || error{InvalidArgument})![:0]u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidArgument;
    const z = try gpa.allocSentinel(u8, s.len, 0);
    @memcpy(z[0..s.len], s);
    return z;
}

fn spawnStatus(gpa: Allocator, argv: []const []const u8, envb: *zc.env.Builder) (Allocator.Error || error{Spawn})!Spawned {
    if (argv.len == 0) return error.Spawn;
    const envp = envb.envp() catch return error.Spawn;
    const zargv = try gpa.allocSentinel(?[*:0]const u8, argv.len, null);
    defer gpa.free(zargv);
    var owned = try gpa.alloc([:0]u8, argv.len);
    var filled: usize = 0;
    defer {
        for (owned[0..filled]) |z| gpa.free(z);
        gpa.free(owned);
    }
    for (argv, 0..) |arg, i| {
        owned[i] = dupeZ(gpa, arg) catch return error.Spawn;
        filled += 1;
        zargv[i] = owned[i].ptr;
    }
    var pipes: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })) != .SUCCESS) return error.Spawn;
    const raw = linux.fork();
    if (linux.errno(raw) != .SUCCESS) {
        sys.close(pipes[0]);
        sys.close(pipes[1]);
        return error.Spawn;
    }
    if (raw == 0) {
        sys.close(pipes[0]);
        const rc = linux.execve(zargv[0].?, zargv.ptr, envp);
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
    var status: i32 = 0;
    const pid: linux.pid_t = @intCast(raw);
    while (true) {
        const wr = linux.waitpid(pid, &status, 0);
        const we = linux.errno(wr);
        if (we == .INTR) continue;
        break;
    }
    if (got == 4) {
        const code: u16 = @intCast(std.mem.readInt(i32, &errbuf, .little));
        return .{ .start = @fromBackingInt(@intCast(code)) };
    }
    const bits: u32 = @bitCast(status);
    if (linux.W.IFEXITED(bits)) return .{ .exit = linux.W.EXITSTATUS(bits) };
    return .{ .signal = @intCast(@backingInt(linux.W.TERMSIG(bits))) };
}

fn chdirPath(path: []const u8) sys.Error!void {
    var buf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&buf, path);
    const rc = linux.chdir(z.ptr);
    const e = linux.errno(rc);
    if (e != .SUCCESS) return sys.failErrno(e);
}

fn mkdirAll(path: []const u8) sys.Error!void {
    if (path.len == 0 or path[0] != '/') return error.InvalidArgument;
    var i: usize = 1;
    while (i <= path.len) {
        var end = i;
        while (end < path.len and path[end] != '/') end += 1;
        if (end > i) {
            const part = path[0..end];
            var buf: [sys.path_max:0]u8 = undefined;
            const z = try sys.z(&buf, part);
            const rc = linux.mkdirat(fsx.cwd, z.ptr, 0o777);
            const e = linux.errno(rc);
            if (e != .SUCCESS and e != .EXIST) return sys.failErrno(e);
            if (e == .EXIST) {
                const st = try fsx.statAt(fsx.cwd, part, true);
                if (!st.isDir()) return error.NotDir;
            }
        }
        if (end >= path.len) break;
        i = end + 1;
    }
}

fn execSpec(gpa: Allocator, argv: []const []const u8, envb: *zc.env.Builder) i32 {
    const envp = envb.envp() catch {
        say("invalid environment");
        return NO_EXEC;
    };
    const zargv = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return NO_EXEC;
    for (argv, 0..) |arg, i| {
        const z = dupeZ(gpa, arg) catch {
            eb.logPrint("guest: {s}: invalid argument", .{argv[0]});
            return NO_EXEC;
        };
        zargv[i] = z.ptr;
    }
    const rc = linux.execve(zargv[0].?, zargv.ptr, envp);
    const err = linux.errno(rc);
    const msg = eb.formatErrno(gpa, err) catch gpa.dupe(u8, "os error") catch return NO_EXEC;
    if (msg.len == 0) {
        eb.logPrint("guest: {s}: errno {d}", .{ argv[0], @backingInt(err) });
    } else {
        eb.logPrint("guest: {s}: {s}", .{ argv[0], msg });
        gpa.free(msg);
    }
    return NO_EXEC;
}

/// Run `spec` with `base` as the starting environment. Returns only on failure.
pub fn runSpec(gpa: Allocator, spec: *const JobSpec, base: *zc.env.Builder) i32 {
    var envb = zc.env.Builder.init(gpa);
    defer envb.deinit();
    for (base.names.items) |n| {
        const v = base.get(n) orelse continue;
        envb.set(n, v) catch return GUEST_INIT;
    }
    var it = spec.env.iterator();
    while (it.next()) |ent| envb.set(ent.key_ptr.*, ent.value_ptr.*) catch return GUEST_INIT;
    for (spec.checks) |check| {
        const ran = spawnStatus(gpa, check, &envb) catch {
            eb.logPrint("guest: check {s}: cannot start", .{check[0]});
            return GUEST_INIT;
        };
        switch (ran) {
            .exit => |c| if (c != 0) {
                eb.logPrint("guest: check {s} failed: exit status: {d}", .{ check[0], c });
                return GUEST_INIT;
            },
            .signal => |s| {
                eb.logPrint("guest: check {s} failed: signal: {d}", .{ check[0], s });
                return GUEST_INIT;
            },
            .start => |e| {
                const msg = eb.formatErrno(gpa, e) catch gpa.dupe(u8, "os error") catch return GUEST_INIT;
                defer if (msg.len != 0) gpa.free(msg);
                eb.logPrint("guest: check {s}: {s}", .{ check[0], if (msg.len == 0) "os error" else msg });
                return GUEST_INIT;
            },
        }
    }
    for (spec.mkdirs) |dir| {
        mkdirAll(dir) catch |e| {
            const msg = osText(gpa, e);
            defer if (msg.len != 0) gpa.free(msg);
            eb.logPrint("guest: {s}: {s}", .{ dir, if (msg.len == 0) "os error" else msg });
            return GUEST_INIT;
        };
    }
    chdirPath(spec.cwd) catch |e| {
        const msg = osText(gpa, e);
        defer if (msg.len != 0) gpa.free(msg);
        eb.logPrint("guest: cd {s}: {s}", .{ spec.cwd, if (msg.len == 0) "os error" else msg });
        return GUEST_INIT;
    };
    return execSpec(gpa, spec.argv, &envb);
}

/// `exec guest-job SPEC`.
pub fn guestJob(gpa: Allocator, path: []const u8) i32 {
    var spec = switch (readSpec(gpa, path) catch return GUEST_INIT) {
        .ok => |s| s,
        .err => |e| {
            defer gpa.free(e);
            say(e);
            return REFUSED;
        },
    };
    defer spec.deinit();
    var base = zc.env.Builder.fromEnv(gpa, zc.env.Env.fromEnvp(std.c.environ)) catch return GUEST_INIT;
    defer base.deinit();
    return runSpec(gpa, &spec, &base);
}

// ---------------------------------------------------------------- guest home

fn writeCompact(gpa: Allocator, out: *std.ArrayList(u8), v: std.json.Value) Allocator.Error!void {
    switch (v) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |n| try out.print(gpa, "{d}", .{n}),
        .float => |n| try out.print(gpa, "{d}", .{n}),
        .number_string => |s| try out.appendSlice(gpa, s),
        .string => |s| try eb.writeJsonString(out, gpa, s),
        .array => |a| {
            try out.append(gpa, '[');
            for (a.items, 0..) |x, i| {
                if (i > 0) try out.append(gpa, ',');
                try writeCompact(gpa, out, x);
            }
            try out.append(gpa, ']');
        },
        .object => |o| {
            try out.append(gpa, '{');
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(gpa);
            var kit = o.iterator();
            while (kit.next()) |ent| try keys.append(gpa, ent.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.lt);
            for (keys.items, 0..) |k, i| {
                if (i > 0) try out.append(gpa, ',');
                try eb.writeJsonString(out, gpa, k);
                try out.append(gpa, ':');
                try writeCompact(gpa, out, o.get(k).?);
            }
            try out.append(gpa, '}');
        },
    }
}

fn passwdHome(gpa: Allocator, uid: linux.uid_t) ?[]u8 {
    const pw = std.c.getpwuid(uid) orelse return null;
    const dir = pw.dir orelse return null;
    return gpa.dupe(u8, std.mem.span(dir)) catch null;
}

fn readOnly(path: []const u8) sys.Error!bool {
    const st = try fsx.statfs(path);
    return st.flags & 1 != 0;
}

fn writePrivate(gpa: Allocator, path: []const u8, data: []const u8) sys.Error!void {
    const fd = try sys.openat(fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
    }, 0o600);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
    try sys.fsync(fd);
    try sys.fchmod(fd, 0o600);
    _ = gpa;
}

fn fieldStr(obj: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = obj.get(k) orelse return null;
    if (v != .string) return null;
    return v.string;
}

fn verifyHome(gpa: Allocator, selected: []const u8, verified: []const u8, env_get: *const fn ([]const u8) ?[]const u8) Allocator.Error!Result([]u8) {
    const text = eb.readRegularFile(gpa, selected, job_limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try ioAt(gpa, selected, e) },
    };
    defer gpa.free(text);
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: invalid JSON", .{selected}) };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .err = try refuse(gpa, "selection is not an object") };
    const sel = parsed.value.object;
    const uid = linux.getuid();
    const home = fieldStr(sel, "guest_home") orelse return .{ .err = try refuse(gpa, "selection has no guest_home") };
    const host = fieldStr(sel, "host_home") orelse return .{ .err = try refuse(gpa, "selection has no host_home") };
    const job = fieldStr(sel, "job") orelse return .{ .err = try refuse(gpa, "job is not text") };
    const uid_v = sel.get("uid") orelse return .{ .err = try refuse(gpa, "selection has no uid") };
    const uid_n: ?u64 = switch (uid_v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
    const job_env = env_get("SLURM_JOB_ID");
    if (uid_n != uid or job_env == null or !std.mem.eql(u8, job_env.?, job)) {
        return .{ .err = try refuse(gpa, "guest home selection identity mismatch") };
    }
    const mode = fieldStr(sel, "mode") orelse return .{ .err = try refuse(gpa, "selection has no mode") };
    const ro_req = sel.get("host_home_readonly_required") orelse return .{ .err = try refuse(gpa, "selection has no host_home_readonly_required") };
    if (!std.mem.eql(u8, mode, "0700") or ro_req != .bool or !ro_req.bool) {
        return .{ .err = try refuse(gpa, "guest home selection must require private permissions and a read-only real home") };
    }
    const home_env = env_get("HOME") orelse return .{ .err = try refuse(gpa, "HOME differs from the selected guest home") };
    if (!std.mem.eql(u8, home_env, home)) return .{ .err = try refuse(gpa, "HOME differs from the selected guest home") };
    const pw = passwdHome(gpa, uid);
    defer if (pw) |p| gpa.free(p);
    if (pw == null or !std.mem.eql(u8, pw.?, home)) return .{ .err = try refuse(gpa, "passwd home differs from HOME") };
    if (home.len == 0 or home[0] != '/') return .{ .err = try refuse(gpa, "guest home must be a real directory without aliases") };
    const meta = fsx.statAt(fsx.cwd, home, false) catch return .{ .err = try refuse(gpa, "guest home must be a real directory without aliases") };
    if (!meta.isDir()) return .{ .err = try refuse(gpa, "guest home must be a real directory without aliases") };
    const real = eb.realpathAlloc(gpa, home) catch return .{ .err = try refuse(gpa, "guest home must be a real directory without aliases") };
    defer gpa.free(real);
    if (!std.mem.eql(u8, real, home)) return .{ .err = try refuse(gpa, "guest home must be a real directory without aliases") };
    if (meta.uid != uid or meta.perm() != 0o700) {
        return .{ .err = try refuse(gpa, "guest home must be owned by the guest UID with mode 0700") };
    }
    const host_st = fsx.statAt(fsx.cwd, host, true) catch return .{ .err = try refuse(gpa, "guest home must differ from the real host home") };
    if (host.len == 0 or host[0] != '/' or !host_st.isDir() or std.mem.eql(u8, host, home) or (host_st.dev == meta.dev and host_st.ino == meta.ino)) {
        return .{ .err = try refuse(gpa, "guest home must differ from the real host home") };
    }
    const host_ro = readOnly(host) catch return .{ .err = try refuse(gpa, "real host home is not mounted read-only") };
    if (!host_ro) return .{ .err = try refuse(gpa, "real host home is not mounted read-only") };
    const home_ro = readOnly(home) catch return .{ .err = try refuse(gpa, "guest home is mounted read-only") };
    if (home_ro) return .{ .err = try refuse(gpa, "guest home is mounted read-only") };
    const probe = try std.fmt.allocPrint(gpa, "{s}/.private-home-writable", .{home});
    defer gpa.free(probe);
    const probe_body = try std.fmt.allocPrint(gpa, "job={s}\n", .{job});
    defer gpa.free(probe_body);
    writePrivate(gpa, probe, probe_body) catch |e| {
        const msg = try ioAt(gpa, probe, e);
        return .{ .err = msg };
    };

    var body = std.json.ObjectMap.empty;
    defer body.deinit(gpa);
    var sit = sel.iterator();
    while (sit.next()) |ent| try body.put(gpa, ent.key_ptr.*, ent.value_ptr.*);
    try body.put(gpa, "guest_home_writable", .{ .bool = true });
    try body.put(gpa, "host_home_readonly", .{ .bool = true });
    try body.put(gpa, "passwd_home", .{ .string = pw.? });
    try body.put(gpa, "write_probe", .{ .string = probe });
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try writeCompact(gpa, &out, .{ .object = body });
    try out.append(gpa, '\n');
    const file_bytes = try gpa.dupe(u8, out.items);
    writePrivate(gpa, verified, file_bytes) catch |e| {
        gpa.free(file_bytes);
        return .{ .err = try ioAt(gpa, verified, e) };
    };
    return .{ .ok = file_bytes };
}

fn environGet(key: []const u8) ?[]const u8 {
    return zc.env.Env.fromEnvp(std.c.environ).get(key);
}

/// `exec guest-home SELECTED VERIFIED`.
pub fn guestHome(gpa: Allocator, selected: []const u8, verified: []const u8) i32 {
    const record = verifyHome(gpa, selected, verified, environGet) catch return GUEST_INIT;
    switch (record) {
        .ok => |json| {
            defer gpa.free(json);
            const line = std.fmt.allocPrint(gpa, "GUEST_HOME_VERIFIED {s}", .{json}) catch return GUEST_INIT;
            defer gpa.free(line);
            if (eb.writeStdoutChecked(gpa, line) catch return GUEST_INIT) |msg| {
                gpa.free(msg);
                return GUEST_INIT;
            }
            return 0;
        },
        .err => |e| {
            defer gpa.free(e);
            eb.logPrint("guest home: {s}", .{e});
            return GUEST_INIT;
        },
    }
}

// ---------------------------------------------------------------- command line

pub const Share = struct { tag: []const u8, readonly: bool, path: []const u8 };
pub const ViewLink = struct { link: []const u8, target: []const u8 };

pub const Params = struct {
    arena: std.heap.ArenaAllocator,
    uid: u32 = 0,
    gid: u32 = 0,
    groups: []u32 = &.{},
    user: []const u8 = "",
    job: []const u8 = "",
    cwd: []const u8 = "",
    home: []const u8 = "",
    root: []const u8 = "r0",
    shares: []Share = &.{},
    view: ?[]const u8 = null,
    links: []ViewLink = &.{},
    identity: ?[]const u8 = null,

    pub fn deinit(self: *Params) void {
        self.arena.deinit();
    }
};

fn hasDotDot(v: []const u8) bool {
    var it = std.mem.splitScalar(u8, v, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return true;
    return false;
}

fn stripSlash(p: []const u8) []const u8 {
    if (p.len <= 1) return p;
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    return p[0..end];
}

fn parentOf(p: []const u8) []const u8 {
    const s = stripSlash(p);
    if (s.len <= 1) return "/";
    const cut = std.mem.lastIndexOfScalar(u8, s, '/') orelse return "/";
    if (cut == 0) return "/";
    return s[0..cut];
}

fn pathSame(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, stripSlash(a), stripSlash(b));
}

/// Parse the `kb.` words of a kernel command line.
pub fn parseCmdline(gpa: Allocator, line: []const u8) Allocator.Error!Result(Params) {
    var p = Params{ .arena = std.heap.ArenaAllocator.init(gpa), .root = "r0" };
    var armed = true;
    errdefer if (armed) p.deinit();
    const a = p.arena.allocator();
    var uid: ?u32 = null;
    var gid: ?u32 = null;
    var job: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    var groups: std.ArrayList(u32) = .empty;
    defer groups.deinit(gpa);
    var shares: std.ArrayList(Share) = .empty;
    defer shares.deinit(gpa);
    var links: std.ArrayList(ViewLink) = .empty;
    defer links.deinit(gpa);

    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i >= line.len) break;
        const start = i;
        while (i < line.len and !std.ascii.isWhitespace(line[i])) i += 1;
        const word = line[start..i];
        const eq = std.mem.indexOfScalar(u8, word, '=') orelse continue;
        const k = word[0..eq];
        const v = word[eq + 1 ..];
        if (std.mem.eql(u8, k, "kb.uid")) {
            uid = idNum(v) orelse {
                const msg = try std.fmt.allocPrint(gpa, "kb.uid must be a non-zero numeric id, not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            };
        } else if (std.mem.eql(u8, k, "kb.gid")) {
            gid = idNum(v) orelse {
                const msg = try std.fmt.allocPrint(gpa, "kb.gid must be a non-zero numeric id, not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            };
        } else if (std.mem.eql(u8, k, "kb.groups")) {
            var git = std.mem.splitScalar(u8, v, ',');
            while (git.next()) |g| {
                if (g.len == 0) continue;
                const n = idNum(g) orelse {
                    const msg = try std.fmt.allocPrint(gpa, "kb.groups: \"{s}\"", .{g});
                    armed = false;
                    p.deinit();
                    return .{ .err = msg };
                };
                try groups.append(gpa, n);
            }
        } else if (std.mem.eql(u8, k, "kb.user")) {
            p.user = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.job")) {
            if (!absOk(v)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.job must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            job = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.cwd")) {
            if (!absOk(v)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.cwd must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            cwd = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.home")) {
            if (!absOk(v)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.home must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            home = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.root")) {
            p.root = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.view")) {
            if (!absOk(v)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.view must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            p.view = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.identity")) {
            if (!absOk(v)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.identity must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            p.identity = try a.dupe(u8, v);
        } else if (std.mem.eql(u8, k, "kb.link")) {
            const colon = std.mem.indexOfScalar(u8, v, ':') orelse {
                const msg = try refuse(gpa, "kb.link needs PATH:TARGET");
                armed = false;
                p.deinit();
                return .{ .err = msg };
            };
            const left = v[0..colon];
            const right = v[colon + 1 ..];
            if (!absOk(left) or !absOk(right)) {
                const msg = try std.fmt.allocPrint(gpa, "kb.link must be an absolute path without .., not \"{s}\"", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            try links.append(gpa, .{ .link = try a.dupe(u8, left), .target = try a.dupe(u8, right) });
        } else if (std.mem.eql(u8, k, "kb.share")) {
            var parts: [3][]const u8 = undefined;
            var n: usize = 0;
            var rest = v;
            while (n < 2) {
                const c = std.mem.indexOfScalar(u8, rest, ':') orelse break;
                parts[n] = rest[0..c];
                n += 1;
                rest = rest[c + 1 ..];
            }
            parts[n] = rest;
            n += 1;
            if (n != 3) {
                const msg = try std.fmt.allocPrint(gpa, "kb.share \"{s}\" is not TAG:MODE:PATH", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            const readonly = if (std.mem.eql(u8, parts[1], "ro"))
                true
            else if (std.mem.eql(u8, parts[1], "rw"))
                false
            else {
                const msg = try std.fmt.allocPrint(gpa, "kb.share \"{s}\": mode must be ro or rw", .{v});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            };
            if (!absOk(parts[2])) {
                const msg = try std.fmt.allocPrint(gpa, "kb.share must be an absolute path without .., not \"{s}\"", .{parts[2]});
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
            try shares.append(gpa, .{
                .tag = try a.dupe(u8, parts[0]),
                .readonly = readonly,
                .path = try a.dupe(u8, parts[2]),
            });
        }
    }
    p.uid = uid orelse {
        const msg = try refuse(gpa, "no kb.uid");
        armed = false;
        p.deinit();
        return .{ .err = msg };
    };
    p.gid = gid orelse {
        const msg = try refuse(gpa, "no kb.gid");
        armed = false;
        p.deinit();
        return .{ .err = msg };
    };
    p.job = job orelse {
        const msg = try refuse(gpa, "no kb.job");
        armed = false;
        p.deinit();
        return .{ .err = msg };
    };
    if (p.user.len == 0) p.user = try std.fmt.allocPrint(a, "uid{d}", .{p.uid});
    p.home = home orelse "/tmp";
    p.cwd = cwd orelse p.home;
    p.groups = try a.dupe(u32, groups.items);
    p.shares = try a.dupe(Share, shares.items);
    p.links = try a.dupe(ViewLink, links.items);
    if (p.view) |view| {
        for (p.links) |link| {
            if (!pathSame(parentOf(link.link), view)) {
                const msg = try refuse(gpa, "every kb.link must name an entry of kb.view");
                armed = false;
                p.deinit();
                return .{ .err = msg };
            }
        }
    } else if (p.links.len != 0) {
        const msg = try refuse(gpa, "kb.link needs kb.view");
        armed = false;
        p.deinit();
        return .{ .err = msg };
    }
    armed = false;
    return .{ .ok = p };
}

fn absOk(v: []const u8) bool {
    if (v.len == 0 or v[0] != '/' or hasDotDot(v)) return false;
    var named = false;
    var it = std.mem.splitScalar(u8, v, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        named = true;
    }
    return named;
}

fn idNum(v: []const u8) ?u32 {
    if (v.len == 0 or v.len > 10) return null;
    for (v) |b| if (!std.ascii.isDigit(b)) return null;
    const n = std.fmt.parseInt(u32, v, 10) catch return null;
    // 0 is root. 0xffffffff is `(uid_t)-1`, which setresuid leaves unchanged.
    if (n == 0 or n == std.math.maxInt(u32)) return null;
    return n;
}

// ---------------------------------------------------------------- PID 1

fn klog(msg: []const u8) void {
    sys.writeAll(1, "[kb-init] ") catch {};
    sys.writeAll(1, msg) catch {};
    sys.writeAll(1, "\n") catch {};
}

fn klogFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch {
        klog("log truncated");
        return;
    };
    klog(msg);
}

fn errnoMsg(gpa: Allocator, e: linux.E) []u8 {
    return eb.formatErrno(gpa, e) catch gpa.dupe(u8, "os error") catch return "";
}

fn mountMsg(gpa: Allocator, src: []const u8, target: []const u8, fstype: []const u8, flags: u32, data: []const u8) ?[]u8 {
    var sb: [sys.path_max:0]u8 = undefined;
    var tb: [sys.path_max:0]u8 = undefined;
    var fb: [64:0]u8 = undefined;
    var db: [160:0]u8 = undefined;
    const zs = sys.z(&sb, src) catch return gpa.dupe(u8, "mount path") catch null;
    const zt = sys.z(&tb, target) catch return gpa.dupe(u8, "mount path") catch null;
    if (fstype.len >= fb.len or data.len >= db.len) return gpa.dupe(u8, "mount path") catch null;
    @memcpy(fb[0..fstype.len], fstype);
    fb[fstype.len] = 0;
    @memcpy(db[0..data.len], data);
    db[data.len] = 0;
    const dat: usize = if (data.len == 0) 0 else @intFromPtr(@as([*:0]const u8, db[0..data.len :0]));
    const rc = linux.mount(zs.ptr, zt.ptr, fb[0..fstype.len :0], flags, dat);
    const e = linux.errno(rc);
    if (e == .SUCCESS) return null;
    const os = errnoMsg(gpa, e);
    const msg = std.fmt.allocPrint(gpa, "mount {s} {s} on {s}: {s}", .{ fstype, src, target, os }) catch os;
    return msg;
}

fn finish(gpa: Allocator, rc: i32) noreturn {
    klogFmt("job exit status: {d}", .{rc});
    const fd = sys.openat(fsx.cwd, "/dev/ttyS1", .{ .ACCMODE = .WRONLY }, 0) catch -1;
    if (fd >= 0) {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "KB_EXIT={d}\n", .{rc}) catch "KB_EXIT=120\n";
        sys.writeAll(fd, line) catch {};
        sys.close(fd);
    }
    linux.sync();
    const mounts = readAll(gpa, "/proc/mounts", 1 << 20) orelse "";
    var points: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, mounts, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var f: [8][]const u8 = undefined;
        var n: usize = 0;
        var rest = line;
        while (n < f.len) {
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse {
                f[n] = rest;
                n += 1;
                break;
            };
            f[n] = rest[0..sp];
            n += 1;
            rest = rest[sp + 1 ..];
        }
        if (n > 2 and std.mem.eql(u8, f[2], "virtiofs")) points.append(gpa, f[1]) catch {};
    }
    std.mem.sort([]const u8, points.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var i = points.items.len;
    while (i > 0) {
        i -= 1;
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, points.items[i]) catch continue;
        if (linux.errno(linux.umount2(z.ptr, 0)) != .SUCCESS) {
            _ = linux.umount2(z.ptr, linux.MNT.DETACH);
        }
    }
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) {
        var req = linux.timespec{ .sec = 5, .nsec = 0 };
        _ = linux.nanosleep(&req, null);
    }
}

fn fail(gpa: Allocator, msg: []const u8) noreturn {
    klogFmt("ERROR: {s}", .{msg});
    finish(gpa, GUEST_INIT);
}

fn readAll(gpa: Allocator, path: []const u8, limit: usize) ?[]u8 {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer sys.close(fd);
    return fsx.readAll(gpa, fd, limit) catch null;
}

fn loadModules(gpa: Allocator) ?[]u8 {
    const order = readAll(gpa, "/lib/modules/order", 1 << 20) orelse "";
    var it = std.mem.splitScalar(u8, order, '\n');
    while (it.next()) |name| {
        if (name.len == 0) continue;
        const path = std.fmt.allocPrint(gpa, "/lib/modules/{s}", .{name}) catch return gpa.dupe(u8, "oom") catch null;
        const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch {
            const os = errnoMsg(gpa, sys.last_errno);
            return std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, os }) catch os;
        };
        const empty: [*:0]const u8 = "";
        const rc = linux.syscall3(.finit_module, @as(u64, @intCast(@as(u32, @bitCast(fd)))), @intFromPtr(empty), 0);
        const e = linux.errno(rc);
        sys.close(fd);
        if (e != .SUCCESS and e != .EXIST) {
            const os = errnoMsg(gpa, e);
            return std.fmt.allocPrint(gpa, "insmod {s}: {s}", .{ name, os }) catch os;
        }
    }
    return null;
}

fn loopbackUp() void {
    const sraw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sraw) != .SUCCESS) return;
    const s: linux.fd_t = @intCast(sraw);
    defer _ = linux.close(s);
    var req: [40]u8 = @splat(0);
    req[0] = 'l';
    req[1] = 'o';
    const setAddr = struct {
        fn go(r: *[40]u8, addr: [4]u8) void {
            @memset(r[16..40], 0);
            std.mem.writeInt(u16, r[16..18], linux.AF.INET, .little);
            @memcpy(r[20..24], &addr);
        }
    }.go;
    setAddr(&req, .{ 127, 0, 0, 1 });
    _ = linux.ioctl(s, linux.SIOCSIFADDR, @intFromPtr(&req));
    setAddr(&req, .{ 255, 0, 0, 0 });
    _ = linux.ioctl(s, linux.SIOCSIFNETMASK, @intFromPtr(&req));
    @memset(req[16..40], 0);
    if (linux.errno(linux.ioctl(s, linux.SIOCGIFFLAGS, @intFromPtr(&req))) == .SUCCESS) {
        var flags = std.mem.readInt(u16, req[16..18], .little);
        flags |= 0x1 | 0x40;
        std.mem.writeInt(u16, req[16..18], flags, .little);
        _ = linux.ioctl(s, linux.SIOCSIFFLAGS, @intFromPtr(&req));
    }
}

fn symlinkAt(target: []const u8, link: []const u8) linux.E {
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    const zt = sys.z(&tb, target) catch return .NAMETOOLONG;
    const zl = sys.z(&lb, link) catch return .NAMETOOLONG;
    _ = linux.unlinkat(fsx.cwd, zl.ptr, 0);
    return linux.errno(linux.symlink(zt.ptr, zl.ptr));
}

fn joinNew(gpa: Allocator, rel: []const u8) []u8 {
    const rest = if (rel.len > 0 and rel[0] == '/') rel[1..] else rel;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ newroot, rest }) catch return "";
}

fn assemble(gpa: Allocator, p: *const Params) ?[]u8 {
    const nodev = linux.MS.NODEV;
    const nosuid = linux.MS.NOSUID;
    const rdonly = linux.MS.RDONLY;
    if (mountMsg(gpa, p.root, newroot, "virtiofs", rdonly | nodev, "")) |e| {
        return std.fmt.allocPrint(gpa, "cannot mount root share \"{s}\": {s}", .{ p.root, e }) catch e;
    }
    if (p.view) |view| {
        const at = joinNew(gpa, view);
        if (mountMsg(gpa, "tmpfs", at, "tmpfs", nodev | nosuid, "mode=755")) |e| return e;
        for (p.links) |link| {
            const dest = joinNew(gpa, link.link);
            const e = symlinkAt(link.target, dest);
            if (e != .SUCCESS) {
                const os = errnoMsg(gpa, e);
                return std.fmt.allocPrint(gpa, "{s} -> {s}: {s}", .{ dest, link.target, os }) catch os;
            }
            klogFmt("view {s} -> {s}", .{ link.link, link.target });
        }
    }
    for (p.shares) |share| {
        const at = joinNew(gpa, share.path);
        const st = fsx.statAt(fsx.cwd, at, true) catch {
            return std.fmt.allocPrint(gpa, "mountpoint {s} does not exist in the read-only root", .{share.path}) catch null;
        };
        if (!st.isDir()) {
            return std.fmt.allocPrint(gpa, "mountpoint {s} does not exist in the read-only root", .{share.path}) catch null;
        }
        const root_st = fsx.statAt(fsx.cwd, newroot, false) catch {
            return std.fmt.allocPrint(gpa, "mountpoint {s} does not exist in the read-only root", .{share.path}) catch null;
        };
        if (st.dev == root_st.dev and st.ino == root_st.ino) {
            return std.fmt.allocPrint(gpa, "share {s} must not cover the guest root", .{share.path}) catch null;
        }
        const ro: u32 = if (share.readonly) rdonly else 0;
        if (mountMsg(gpa, share.tag, at, "virtiofs", ro | nodev | nosuid, "")) |e| return e;
        klogFmt("share {s} -> {s} ({s})", .{ share.tag, share.path, if (share.readonly) "ro" else "rw" });
    }
    const proc_at = joinNew(gpa, "proc");
    const sys_at = joinNew(gpa, "sys");
    const dev_at = joinNew(gpa, "dev");
    if (mountMsg(gpa, "proc", proc_at, "proc", 0, "")) |e| return e;
    if (mountMsg(gpa, "sysfs", sys_at, "sysfs", 0, "")) |e| return e;
    if (mountMsg(gpa, "devtmpfs", dev_at, "devtmpfs", 0, "")) |e| return e;
    for ([_][]const u8{ "dev/pts", "dev/shm" }) |d| {
        _ = mkdirAll(joinNew(gpa, d)) catch {};
    }
    const dev_links = [_][2][]const u8{
        .{ "fd", "/proc/self/fd" },
        .{ "stdin", "/proc/self/fd/0" },
        .{ "stdout", "/proc/self/fd/1" },
        .{ "stderr", "/proc/self/fd/2" },
    };
    for (dev_links) |pair| {
        const link = std.fmt.allocPrint(gpa, "{s}/dev/{s}", .{ newroot, pair[0] }) catch continue;
        const e = symlinkAt(pair[1], link);
        if (e != .SUCCESS) {
            const os = errnoMsg(gpa, e);
            return std.fmt.allocPrint(gpa, "{s} -> {s}: {s}", .{ link, pair[1], os }) catch os;
        }
    }
    if (mountMsg(gpa, "devpts", joinNew(gpa, "dev/pts"), "devpts", 0, "gid=5,mode=620,ptmxmode=666")) |e| return e;
    if (mountMsg(gpa, "tmpfs", joinNew(gpa, "dev/shm"), "tmpfs", nosuid | nodev, "mode=1777")) |e| return e;
    for ([_][]const u8{ "tmp", "var/tmp", "run" }) |d| {
        const at = joinNew(gpa, d);
        const st = fsx.statAt(fsx.cwd, at, true) catch continue;
        if (!st.isDir()) continue;
        if (mountMsg(gpa, "tmpfs", at, "tmpfs", nosuid | nodev, "mode=1777")) |e| return e;
    }
    if (p.identity) |identity| {
        for ([_][]const u8{ "passwd", "group", "hosts" }) |file| {
            const src = std.fmt.allocPrint(gpa, "{s}/{s}", .{ joinNew(gpa, identity), file }) catch return null;
            const bytes = readAll(gpa, src, 1 << 20) orelse {
                return std.fmt.allocPrint(gpa, "identity file {s}: not found", .{file}) catch null;
            };
            const copy = std.fmt.allocPrint(gpa, "/kb-{s}", .{file}) catch return null;
            const fd = sys.openat(fsx.cwd, copy, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch {
                return gpa.dupe(u8, "identity copy") catch null;
            };
            sys.writeAll(fd, bytes) catch {
                sys.close(fd);
                return gpa.dupe(u8, "identity copy") catch null;
            };
            sys.fchmod(fd, 0o644) catch {
                sys.close(fd);
                return gpa.dupe(u8, "identity permissions") catch null;
            };
            sys.close(fd);
            const dst = std.fmt.allocPrint(gpa, "{s}/etc/{s}", .{ newroot, file }) catch return null;
            if (mountMsg(gpa, copy, dst, "", linux.MS.BIND, "")) |e| return e;
        }
    }
    return null;
}

const CapHdr = extern struct { version: u32, pid: i32 };
const CapDat = extern struct { effective: u32, permitted: u32, inheritable: u32 };

fn becomeJob(gpa: Allocator, p: *const Params) noreturn {
    const code: i32 = blk: {
        const nullfd = linux.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(nullfd) == .SUCCESS) _ = linux.dup2(@intCast(nullfd), 0);
        var rb: [sys.path_max:0]u8 = undefined;
        const rootz = sys.z(&rb, newroot) catch break :blk GUEST_INIT;
        if (linux.errno(linux.chroot(rootz.ptr)) != .SUCCESS or linux.errno(linux.chdir("/")) != .SUCCESS) {
            const os = errnoMsg(gpa, sys.last_errno);
            klogFmt("ERROR: chroot: {s}", .{os});
            break :blk GUEST_INIT;
        }
        var last: u64 = 63;
        if (readAll(gpa, "/proc/sys/kernel/cap_last_cap", 64)) |t| {
            last = std.fmt.parseInt(u64, std.mem.trim(u8, t, " \t\r\n"), 10) catch 63;
        }
        var cap: u64 = 0;
        while (cap <= last) : (cap += 1) {
            _ = linux.prctl(@backingInt(linux.PR.CAPBSET_DROP), cap, 0, 0, 0);
        }
        _ = linux.prctl(@backingInt(linux.PR.CAP_AMBIENT), 4, 0, 0, 0);
        if (p.groups.len == 0) {
            const dummy: [1]linux.gid_t = .{0};
            const grc = linux.setgroups(0, &dummy);
            const ge = linux.errno(grc);
            if (ge != .SUCCESS) {
                klogFmt("ERROR: setgroups: {s}", .{errnoMsg(gpa, ge)});
                break :blk GUEST_INIT;
            }
        } else if (linux.errno(linux.setgroups(p.groups.len, p.groups.ptr)) != .SUCCESS) {
            klog("ERROR: setgroups");
            break :blk GUEST_INIT;
        }
        if (linux.errno(linux.setresgid(p.gid, p.gid, p.gid)) != .SUCCESS or linux.errno(linux.setresuid(p.uid, p.uid, p.uid)) != .SUCCESS) {
            klog("ERROR: set ids");
            break :blk GUEST_INIT;
        }
        if (linux.getuid() != p.uid or linux.getgid() != p.gid) {
            klog("ERROR: ids unchanged");
            break :blk GUEST_INIT;
        }
        var hdr = CapHdr{ .version = 0x20080522, .pid = 0 };
        var data = [2]CapDat{
            .{ .effective = 0, .permitted = 0, .inheritable = 0 },
            .{ .effective = 0, .permitted = 0, .inheritable = 0 },
        };
        if (linux.errno(linux.syscall2(.capset, @intFromPtr(&hdr), @intFromPtr(&data))) != .SUCCESS) {
            klog("ERROR: capset");
            break :blk GUEST_INIT;
        }
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
            klog("ERROR: no_new_privs");
            break :blk GUEST_INIT;
        }
        if (chdirPath(p.cwd)) |_| {} else |_| break :blk NO_CWD;
        var spec = switch (readSpec(gpa, p.job) catch break :blk GUEST_INIT) {
            .ok => |s| s,
            .err => |e| {
                klogFmt("ERROR: {s}", .{e});
                break :blk GUEST_INIT;
            },
        };
        var base = zc.env.Builder.init(gpa);
        const pairs = [_][2][]const u8{
            .{ "HOME", p.home },
            .{ "USER", p.user },
            .{ "LOGNAME", p.user },
            .{ "LANG", "C.UTF-8" },
            .{ "TERM", "dumb" },
            .{ "PATH", "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin" },
            .{ "KB_GUEST", "1" },
            .{ "KB_JOB", p.job },
        };
        for (pairs) |pair| base.set(pair[0], pair[1]) catch break :blk GUEST_INIT;
        break :blk runSpec(gpa, &spec, &base);
    };
    linux.exit_group(@intCast(code));
}

/// PID 1 of the guest. Never returns.
pub fn pid1() noreturn {
    const gpa = std.heap.page_allocator;
    for ([_][2][]const u8{ .{ "proc", "/proc" }, .{ "sysfs", "/sys" }, .{ "devtmpfs", "/dev" } }) |row| {
        _ = mountMsg(gpa, row[0], row[1], row[0], 0, "");
    }
    const cons = linux.openat(fsx.cwd, "/dev/console", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(cons) == .SUCCESS) {
        const fd: linux.fd_t = @intCast(cons);
        var n: linux.fd_t = 0;
        while (n < 3) : (n += 1) _ = linux.dup2(fd, n);
        if (fd > 2) _ = linux.close(fd);
    }
    const line = readAll(gpa, "/proc/cmdline", 1 << 20) orelse "";
    var params = switch (parseCmdline(gpa, line) catch fail(gpa, "oom")) {
        .ok => |p| p,
        .err => |e| fail(gpa, e),
    };
    const release = readAll(gpa, "/proc/sys/kernel/osrelease", 256) orelse "";
    const cpus = sysconf(84);
    var mem: []const u8 = "?";
    if (readAll(gpa, "/proc/meminfo", 4096)) |m| {
        var lit = std.mem.splitScalar(u8, m, '\n');
        if (lit.next()) |first| {
            var wit = std.mem.tokenizeAny(u8, first, " \t");
            _ = wit.next();
            if (wit.next()) |kb| mem = kb;
        }
    }
    klogFmt("kernel {s}, {d} vCPU, {s} kB", .{ std.mem.trim(u8, release, " \t\r\n"), cpus, mem });
    if (loadModules(gpa)) |e| fail(gpa, e);
    if (assemble(gpa, &params)) |e| fail(gpa, e);
    loopbackUp();
    _ = linux.syscall2(.sethostname, @intFromPtr("kb-guest"), 8);
    var lim = linux.rlimit{ .cur = 65536, .max = 65536 };
    _ = linux.setrlimit(.NOFILE, &lim);
    const job_at = joinNew(gpa, params.job);
    const job_st = fsx.statAt(fsx.cwd, job_at, true) catch fail(gpa, "job spec not visible");
    if (!job_st.isReg()) {
        klogFmt("job spec {s} not visible in the guest", .{params.job});
        finish(gpa, GUEST_INIT);
    }
    klogFmt("running {s} as uid={d} gid={d} groups={d} cwd={s}", .{ params.job, params.uid, params.gid, params.groups.len, params.cwd });
    const raw = linux.fork();
    if (linux.errno(raw) != .SUCCESS) {
        klog("fork");
        finish(gpa, GUEST_INIT);
    }
    if (raw == 0) {
        _ = linux.setpgid(0, 0);
        becomeJob(gpa, &params);
    }
    const child: linux.pid_t = @intCast(raw);
    _ = linux.setpgid(child, child);
    var leader_rc: ?i32 = null;
    var reap_deadline: i64 = 0;
    while (true) {
        var status: i32 = 0;
        const flags: u32 = if (leader_rc != null) linux.W.NOHANG else 0;
        const wr = linux.waitpid(-1, &status, flags);
        const e = linux.errno(wr);
        if (e == .INTR) continue;
        if (e == .CHILD) finish(gpa, leader_rc orelse GUEST_INIT);
        if (leader_rc != null and e == .SUCCESS and wr == 0) {
            if (zc.time.monotonicMs() >= reap_deadline) finish(gpa, leader_rc.?);
            var req = linux.timespec{ .sec = 0, .nsec = 50_000_000 };
            _ = linux.nanosleep(&req, null);
            continue;
        }
        if (e != .SUCCESS) continue;
        if (@as(linux.pid_t, @intCast(wr)) == child) {
            const bits: u32 = @bitCast(status);
            const rc: i32 = if (linux.W.IFEXITED(bits))
                linux.W.EXITSTATUS(bits)
            else
                128 + @as(i32, @intCast(@backingInt(linux.W.TERMSIG(bits))));
            leader_rc = rc;
            reap_deadline = zc.time.monotonicMs() + 5_000;
            _ = linux.kill(-child, .KILL);
        }
    }
}

extern "c" fn sysconf(sc: c_int) c_long;

test "the command line names the job and its shares" {
    const gpa = std.testing.allocator;
    const line = "console=ttyS0 kb.uid=1001 kb.gid=1002 kb.groups=1002,30 kb.user=jenkins kb.job=/w/job.json kb.cwd=/w kb.home=/h kb.share=s1:ro:/cvmfs kb.share=s2:rw:/w kb.view=/sw kb.link=/sw/arch:/data/arch kb.identity=/w/identity";
    var p = switch (try parseCmdline(gpa, line)) {
        .ok => |x| x,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            gpa.free(e);
            return error.Parse;
        },
    };
    defer p.deinit();
    try std.testing.expectEqual(@as(u32, 1001), p.uid);
    try std.testing.expectEqual(@as(u32, 1002), p.gid);
    try std.testing.expectEqualSlices(u32, &.{ 1002, 30 }, p.groups);
    try std.testing.expectEqualStrings("/w/job.json", p.job);
    try std.testing.expectEqual(@as(usize, 2), p.shares.len);
    try std.testing.expectEqualStrings("s1", p.shares[0].tag);
    try std.testing.expect(p.shares[0].readonly);
    try std.testing.expectEqualStrings("/cvmfs", p.shares[0].path);
    try std.testing.expectEqualStrings("s2", p.shares[1].tag);
    try std.testing.expect(!p.shares[1].readonly);
    try std.testing.expectEqual(@as(usize, 1), p.links.len);
    try std.testing.expectEqualStrings("/sw/arch", p.links[0].link);
    try std.testing.expectEqualStrings("/data/arch", p.links[0].target);
    try std.testing.expectEqualStrings("r0", p.root);
}

test "root ids relative paths and stray links are refused" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{
        "kb.uid=0 kb.gid=5 kb.job=/j",
        "kb.uid=5 kb.gid=5 kb.job=j",
        "kb.uid=5 kb.gid=5 kb.job=/a/../j",
        "kb.uid=5 kb.gid=5 kb.job=/j kb.share=s:rx:/p",
        "kb.uid=5 kb.gid=5 kb.job=/j kb.link=/sw/a:/t",
        "kb.uid=5 kb.gid=5 kb.job=/j kb.view=/sw kb.link=/other/a:/t",
        "kb.gid=5 kb.job=/j",
    };
    for (bad) |line| {
        const r = try parseCmdline(gpa, line);
        switch (r) {
            .err => |e| gpa.free(e),
            .ok => |*x| {
                var q = x.*;
                q.deinit();
                return error.UnexpectedSuccess;
            },
        }
    }
    var p = switch (try parseCmdline(gpa, "kb.uid=5 kb.gid=6 kb.job=/j")) {
        .ok => |x| x,
        .err => |e| {
            gpa.free(e);
            return error.Parse;
        },
    };
    defer p.deinit();
    try std.testing.expectEqualStrings("uid5", p.user);
    try std.testing.expectEqualStrings("/tmp", p.home);
    try std.testing.expectEqualStrings("/tmp", p.cwd);
}

test "the initramfs is a newc archive with init and the module order" {
    const gpa = std.testing.allocator;
    const mods = [_]Module{
        .{ .name = "fuse.ko", .data = "F" },
        .{ .name = "virtiofs.ko", .data = "V" },
    };
    const a = try initramfs(gpa, "ELF", &mods);
    defer gpa.free(a);
    try std.testing.expect(std.mem.startsWith(u8, a, "070701"));
    try std.testing.expectEqual(@as(usize, 0), a.len % 4);
    for ([_][]const u8{ "dev/console", "init", "lib/modules/fuse.ko", "lib/modules/virtiofs.ko", "TRAILER!!!" }) |name| {
        const at = std.mem.indexOf(u8, a, name) orelse return error.Missing;
        try std.testing.expectEqual(@as(u8, 0), a[at + name.len]);
    }
    try std.testing.expect(std.mem.indexOf(u8, a, "fuse.ko\nvirtiofs.ko\n") != null);
    const at = (std.mem.indexOf(u8, a, "dev/console") orelse return error.Missing) - 110;
    try std.testing.expectEqualStrings("00002180", a[at + 14 .. at + 22]);
    try std.testing.expectEqualStrings("0000000500000001", a[at + 78 .. at + 94]);
    const gz = try initramfsGzip(gpa, "ELF", &mods);
    defer gpa.free(gz);
    try std.testing.expect(gz.len >= 2 and gz[0] == 0x1f and gz[1] == 0x8b);
}

test "only an elf without an interpreter is static" {
    var elf = try std.testing.allocator.alloc(u8, 64 + 56);
    defer std.testing.allocator.free(elf);
    @memset(elf, 0);
    @memcpy(elf[0..6], "\x7fELF\x02\x01");
    elf[32] = 64;
    elf[54] = 56;
    elf[56] = 1;
    elf[64] = 1;
    try std.testing.expect(staticElf(elf));
    elf[64] = 3;
    try std.testing.expect(!staticElf(elf));
    elf[56] = 2;
    elf[64] = 1;
    try std.testing.expect(!staticElf(elf));
    try std.testing.expect(!staticElf("#!/bin/sh\n"));
}

fn scratch(gpa: Allocator) ![]u8 {
    var rnd: [4]u8 = undefined;
    _ = try sys.call(linux.getrandom, .{ &rnd, rnd.len, @as(u32, 0) });
    const path = try std.fmt.allocPrint(gpa, "/tmp/eb-guest-{d}-{x}", .{ linux.getpid(), std.mem.readInt(u32, &rnd, .little) });
    errdefer gpa.free(path);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, path)).ptr, @as(linux.mode_t, 0o700) });
    return path;
}

test "a spec needs its schema and absolute programs" {
    const gpa = std.testing.allocator;
    const dir = try scratch(gpa);
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const path = try std.fmt.allocPrint(gpa, "{s}/job.json", .{dir});
    defer gpa.free(path);
    const ok_text = "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"/\",\"argv\":[\"/bin/true\"]}";
    const fd0 = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(fd0, ok_text);
    sys.close(fd0);
    var ok = switch (try readSpec(gpa, path)) {
        .ok => |s| s,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            gpa.free(e);
            return error.Spec;
        },
    };
    ok.deinit();
    const bads = [_][]const u8{
        "{\"schema\":\"other\",\"cwd\":\"/\",\"argv\":[\"/bin/true\"]}",
        "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"/\",\"argv\":[\"true\"]}",
        "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"rel\",\"argv\":[\"/bin/true\"]}",
        "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"/\",\"argv\":[\"/bin/true\"],\"checks\":[[\"x\"]]}",
        "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"/\",\"argv\":[\"/bin/true\"],\"extra\":1}",
        "{\"schema\":\"eb-pipeline-guest-job-1\",\"cwd\":\"/\",\"argv\":[\"/bin/true\"],\"env\":{\"A=B\":\"1\"}}",
    };
    for (bads) |text| {
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        try sys.writeAll(fd, text);
        sys.close(fd);
        const r = try readSpec(gpa, path);
        switch (r) {
            .err => |e| gpa.free(e),
            .ok => |*s| {
                var spec = s.*;
                spec.deinit();
                return error.UnexpectedSuccess;
            },
        }
    }
}

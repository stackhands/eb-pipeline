//! `install`: release binaries checked against the SHA-256 the site file pins,
//! under `<root>/<name>/<version>/<name>`.
//!
//! HTTPS, xz, and tar run in this process. The new program is the only other
//! process, asked for `--version`. A proxy is used only when the site file
//! names one.
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const sys = eb.sys;
const fsx = eb.fsx;

pub const Install = schema.Install;
pub const InstallTool = schema.InstallTool;

/// Called with each progress line. The slice is valid only for the call.
pub const Log = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, msg: []const u8) void,
};

pub const Fail = union(enum) { ok: void, err: []u8 };
pub const HexFile = union(enum) { ok: [64]u8, err: []u8 };
pub const ToolList = union(enum) { ok: []*const InstallTool, err: []u8 };

/// Where a tool is installed: `<root>/<name>/<version>/<name>`.
pub fn dest(gpa: Allocator, inst: *const Install, t: *const InstallTool) Allocator.Error![]u8 {
    return std.fs.path.join(gpa, &.{ inst.root, t.name, t.version, t.name });
}

/// The digest the installed program must have.
pub fn programDigest(t: *const InstallTool) []const u8 {
    return t.program_sha256 orelse t.sha256;
}

/// The file name of an asset: the last part of its URL's path.
pub fn assetName(url: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const path = url[0..cut];
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// SHA-256 of a regular file, as lowercase hex. A symbolic link, a directory,
/// or a special file is an error.
pub fn sha256File(gpa: Allocator, path: []const u8) (Allocator.Error)!HexFile {
    const st = fsx.statAt(fsx.cwd, path, false) catch |err| {
        return .{ .err = try pathMsg(gpa, path, err) };
    };
    if (!st.isReg()) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: not a regular file", .{path}) };
    }
    const fd = eb.openRegularFile(path) catch |err| {
        return .{ .err = try pathMsg(gpa, path, err) };
    };
    defer sys.close(fd);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [1 << 16]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch |err| {
            return .{ .err = try pathMsg(gpa, path, err) };
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .ok = hex32(digest) };
}

/// The tools named, or every tool when `only` is empty. A name the table
/// does not have is an error.
pub fn selected(gpa: Allocator, inst: *const Install, only: []const []const u8) Allocator.Error!ToolList {
    for (only) |name| {
        var found = false;
        for (inst.tools) |*t| {
            if (std.mem.eql(u8, t.name, name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            return .{ .err = try std.fmt.allocPrint(gpa, "--tool {s}: [[install.tools]] has no such name", .{name}) };
        }
    }
    var out: std.ArrayList(*const InstallTool) = .empty;
    errdefer out.deinit(gpa);
    for (inst.tools) |*t| {
        if (only.len == 0 or listHas(only, t.name)) {
            try out.append(gpa, t);
        }
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

/// Every problem of the installed programs. Nothing is written.
pub fn verify(gpa: Allocator, inst: *const Install, tools: []const *const InstallTool) Allocator.Error![][]u8 {
    var bad: std.ArrayList([]u8) = .empty;
    errdefer {
        for (bad.items) |m| gpa.free(m);
        bad.deinit(gpa);
    }
    for (tools) |t| {
        const path = try dest(gpa, inst, t);
        defer gpa.free(path);
        const want = programDigest(t);
        switch (try sha256File(gpa, path)) {
            .err => |e| {
                defer gpa.free(e);
                try bad.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: {s}", .{ t.name, t.version, e }));
            },
            .ok => |got| {
                if (!std.mem.eql(u8, &got, want)) {
                    try bad.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: {s} has sha256 {s}, not the pinned {s}", .{ t.name, t.version, path, got, want }));
                }
            },
        }
    }
    return try bad.toOwnedSlice(gpa);
}

/// Install each tool that does not have its pinned digest, under the lock.
/// The first failure stops the install; a tool installed before it stays.
pub fn install(gpa: Allocator, inst: *const Install, tools: []const *const InstallTool, log: Log) Allocator.Error!Fail {
    mkdirAll(inst.root, 0o755) catch |err| {
        return .{ .err = try pathMsg(gpa, inst.root, err) };
    };
    const held = switch (try lock(gpa, inst.root)) {
        .err => |e| return .{ .err = e },
        .ok => |fd| fd,
    };
    defer sys.close(held);

    const work = switch (try eb.privateDirIn(gpa, inst.root, ".install-work")) {
        .err => |e| {
            defer gpa.free(e);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot make a work directory: {s}", .{e}) };
        },
        .ok => |p| p,
    };
    defer gpa.free(work);
    defer eb.removeTree(gpa, work);

    for (tools) |t| {
        switch (try installOne(gpa, inst, t, work, log)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
    }
    return .{ .ok = {} };
}

fn installOne(gpa: Allocator, inst: *const Install, t: *const InstallTool, work: []const u8, log: Log) Allocator.Error!Fail {
    const path = try dest(gpa, inst, t);
    defer gpa.free(path);
    const want = programDigest(t);
    switch (try sha256File(gpa, path)) {
        .ok => |got| if (std.mem.eql(u8, &got, want)) {
            const msg = try std.fmt.allocPrint(gpa, "{s} {s}: already at {s}", .{ t.name, t.version, path });
            defer gpa.free(msg);
            log.func(log.ctx, msg);
            return .{ .ok = {} };
        } else {
            const msg = try std.fmt.allocPrint(gpa, "{s} {s}: {s} does not have the pinned sha256; installing it again", .{ t.name, t.version, path });
            defer gpa.free(msg);
            log.func(log.ctx, msg);
        },
        .err => |e| gpa.free(e),
    }

    const tool_work = try std.fs.path.join(gpa, &.{ work, t.name });
    defer gpa.free(tool_work);
    mkdirOne(tool_work, 0o700) catch |err| {
        return .{ .err = try pathMsg(gpa, tool_work, err) };
    };

    const asset = try std.fs.path.join(gpa, &.{ tool_work, "asset" });
    defer gpa.free(asset);
    switch (try fetch(gpa, inst, t, asset)) {
        .err => |e| return .{ .err = e },
        .ok => {},
    }
    const asset_hex = switch (try sha256File(gpa, asset)) {
        .err => |e| return .{ .err = e },
        .ok => |h| h,
    };
    if (!std.mem.eql(u8, &asset_hex, t.sha256)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: the asset has sha256 {s}, not the pinned {s}", .{ t.url, asset_hex, t.sha256 }) };
    }

    const program = if (t.member) |member| blk: {
        const program = try std.fs.path.join(gpa, &.{ tool_work, "program" });
        switch (try takeMember(gpa, asset, member, program)) {
            .err => |e| {
                gpa.free(program);
                return .{ .err = e };
            },
            .ok => {},
        }
        break :blk program;
    } else try gpa.dupe(u8, asset);
    defer gpa.free(program);

    const got = switch (try sha256File(gpa, program)) {
        .err => |e| return .{ .err = e },
        .ok => |h| h,
    };
    if (!std.mem.eql(u8, &got, want)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} {s}: the program has sha256 {s}, not the pinned {s}", .{ t.name, t.version, got, want }) };
    }

    const parent = std.fs.path.dirname(path) orelse path;
    mkdirAll(parent, 0o755) catch |err| {
        return .{ .err = try pathMsg(gpa, parent, err) };
    };
    const new_path = try std.fmt.allocPrint(gpa, "{s}/.{s}.new", .{ parent, t.name });
    defer gpa.free(new_path);
    sys.unlinkat(fsx.cwd, new_path, 0) catch |err| switch (err) {
        error.NotFound => {},
        else => return .{ .err = try pathMsg(gpa, new_path, err) },
    };

    {
        const from = eb.openRegularFile(program) catch |err| {
            return .{ .err = try pathMsg(gpa, program, err) };
        };
        defer sys.close(from);
        const to = switch (try createNew(gpa, new_path, 0o755)) {
            .err => |e| return .{ .err = e },
            .ok => |fd| fd,
        };
        defer sys.close(to);
        if (copyFd(from, to)) |_| {} else |err| {
            return .{ .err = try pathMsg(gpa, new_path, err) };
        }
        sys.fsync(to) catch |err| {
            return .{ .err = try pathMsg(gpa, new_path, err) };
        };
    }

    switch (try versionOk(gpa, new_path, t.version)) {
        .err => |e| {
            sys.unlinkat(fsx.cwd, new_path, 0) catch {};
            return .{ .err = e };
        },
        .ok => {},
    }
    sys.renameat(fsx.cwd, new_path, fsx.cwd, path) catch |err| {
        return .{ .err = try pathMsg(gpa, path, err) };
    };
    const msg = try std.fmt.allocPrint(gpa, "{s} {s}: installed at {s}", .{ t.name, t.version, path });
    defer gpa.free(msg);
    log.func(log.ctx, msg);
    return .{ .ok = {} };
}

const FdResult = union(enum) { ok: sys.fd_t, err: []u8 };

fn lock(gpa: Allocator, root: []const u8) Allocator.Error!FdResult {
    const path = try std.fs.path.join(gpa, &.{ root, ".install.lock" });
    defer gpa.free(path);
    const fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
    }, 0o600) catch |err| {
        return .{ .err = try pathMsg(gpa, path, err) };
    };
    errdefer sys.close(fd);
    while (true) {
        const rc = linux.flock(fd, @as(i32, std.posix.LOCK.EX));
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .ok = fd },
            .INTR => continue,
            else => |e| {
                const inner = try eb.formatErrno(gpa, e);
                defer gpa.free(inner);
                return .{ .err = try std.fmt.allocPrint(gpa, "lock {s}: {s}", .{ path, inner }) };
            },
        }
    }
}

fn createNew(gpa: Allocator, path: []const u8, mode: linux.mode_t) Allocator.Error!FdResult {
    const fd = sys.openat(fsx.cwd, path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, mode) catch |err| {
        return .{ .err = try pathMsg(gpa, path, err) };
    };
    return .{ .ok = fd };
}

fn fetch(gpa: Allocator, inst: *const Install, t: *const InstallTool, to: []const u8) Allocator.Error!Fail {
    const out = switch (try createNew(gpa, to, 0o600)) {
        .err => |e| return .{ .err = e },
        .ok => |fd| fd,
    };
    defer sys.close(out);
    if (inst.asset_dir) |dir| {
        const name = assetName(t.url);
        const from = try std.fs.path.join(gpa, &.{ dir, name });
        defer gpa.free(from);
        const in_fd = eb.openRegularFile(from) catch |err| {
            return .{ .err = try pathMsg(gpa, from, err) };
        };
        defer sys.close(in_fd);
        copyFd(in_fd, out) catch |err| {
            return .{ .err = try pathMsg(gpa, from, err) };
        };
    } else {
        switch (try downloadHttps(gpa, inst, t.url, out)) {
            .err => |e| return .{ .err = e },
            .ok => {},
        }
    }
    sys.fsync(out) catch |err| {
        return .{ .err = try pathMsg(gpa, to, err) };
    };
    return .{ .ok = {} };
}

fn downloadHttps(gpa: Allocator, inst: *const Install, url: []const u8, out: sys.fd_t) Allocator.Error!Fail {
    if (url.len < 8 or !std.ascii.eqlIgnoreCase(url[0..8], "https://")) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: URL scheme is not https", .{url}) };
    }
    var proxy_state: ?ProxyHold = null;
    defer if (proxy_state) |*p| p.auth.deinit();
    if (inst.proxy) |proxy_url| {
        proxy_state = .{ .auth = .init(gpa) };
        if (proxy_state) |*hold| {
            hold.bind(proxy_url) catch {
                return .{ .err = try std.fmt.allocPrint(gpa, "install.proxy: {s}", .{proxy_url}) };
            };
        }
    }

    const http_gpa = std.heap.page_allocator;
    var threaded = std.Io.Threaded.init(http_gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var client: std.http.Client = .{ .allocator = http_gpa, .io = io };
    defer client.deinit();
    if (proxy_state) |*p| client.https_proxy = &p.proxy;

    var wbuf: [1 << 16]u8 = undefined;
    var writer = FdWriter.init(out, &wbuf);
    var ctx = FetchCtx{
        .client = &client,
        .url = url,
        .writer = &writer,
    };

    var group: std.Io.Group = .init;
    if (group.concurrent(io, httpTask, .{&ctx})) |_| {
        const start = zc.time.monotonicMs();
        const limit = @as(i64, @intCast(inst.timeout_seconds)) * 1000;
        while (!ctx.done.load(.acquire)) {
            if (zc.time.monotonicMs() - start >= limit) {
                ctx.cancel_requested.store(true, .release);
                group.cancel(io);
                break;
            }
            const req: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
            _ = linux.nanosleep(&req, null);
        }
        if (!ctx.cancel_requested.load(.acquire)) {
            group.await(io) catch {};
        }
    } else |_| {
        httpTask(&ctx);
    }

    return switch (ctx.outcome) {
        .pending, .timed_out => .{ .err = try std.fmt.allocPrint(gpa, "{s}: timed out", .{url}) },
        .failed => |m| .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ url, m }) },
        .write => |err| .{ .err = try pathMsg(gpa, url, err) },
        .status => |status| blk: {
            if (status.class() != .success) {
                break :blk .{ .err = try std.fmt.allocPrint(gpa, "{s}: http status {d}", .{ url, @backingInt(status) }) };
            }
            break :blk .{ .ok = {} };
        },
    };
}

const FetchCtx = struct {
    client: *std.http.Client,
    url: []const u8,
    writer: *FdWriter,
    outcome: Outcome = .pending,
    done: std.atomic.Value(bool) = .init(false),
    cancel_requested: std.atomic.Value(bool) = .init(false),
    errbuf: [240]u8 = undefined,

    const Outcome = union(enum) {
        pending,
        status: std.http.Status,
        failed: []const u8,
        timed_out,
        write: sys.Error,
    };

    fn fail(self: *FetchCtx, msg: []const u8) void {
        const n = @min(msg.len, self.errbuf.len);
        @memcpy(self.errbuf[0..n], msg[0..n]);
        self.outcome = .{ .failed = self.errbuf[0..n] };
    }
};

fn httpTask(ctx: *FetchCtx) void {
    defer ctx.done.store(true, .release);
    const result = ctx.client.fetch(.{
        .location = .{ .url = ctx.url },
        .response_writer = &ctx.writer.interface,
        .keep_alive = false,
    }) catch |err| {
        if (err == error.Canceled or ctx.cancel_requested.load(.acquire)) {
            ctx.outcome = .timed_out;
            return;
        }
        if (err == error.WriteFailed) {
            ctx.outcome = .{ .write = ctx.writer.err };
            return;
        }
        ctx.fail(@errorName(err));
        return;
    };
    ctx.writer.interface.flush() catch {
        ctx.outcome = .{ .write = ctx.writer.err };
        return;
    };
    ctx.outcome = .{ .status = result.status };
}

const ProxyHold = struct {
    /// `proxy.host.bytes` may point into this buffer, so the value stays put
    /// after `bind`.
    host_buf: [std.Io.net.HostName.max_len]u8 = undefined,
    proxy: std.http.Client.Proxy = undefined,
    auth: std.Io.Writer.Allocating,
    has_auth: bool = false,

    fn bind(self: *ProxyHold, proxy_url: []const u8) error{BadProxy}!void {
        const uri = std.Uri.parse(proxy_url) catch return error.BadProxy;
        const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.BadProxy;
        const host = std.Io.net.HostName.fromUri(uri, &self.host_buf) catch return error.BadProxy;
        if (proxyHasUser(proxy_url)) {
            std.http.Client.basic_authorization.write(uri, &self.auth.writer) catch return error.BadProxy;
            self.has_auth = true;
        }
        self.proxy = .{
            .protocol = protocol,
            .host = host,
            .authorization = if (self.has_auth) self.auth.written() else null,
            .port = uri.port orelse switch (protocol) {
                .plain => 80,
                .tls => 443,
            },
            .supports_connect = true,
        };
    }
};

fn proxyHasUser(url: []const u8) bool {
    const rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    const at = std.mem.indexOfScalar(u8, rest, '@') orelse return false;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return at < slash;
}

fn takeMember(gpa: Allocator, asset: []const u8, member: []const u8, to: []const u8) Allocator.Error!Fail {
    const in_fd = eb.openRegularFile(asset) catch |err| {
        return .{ .err = try pathMsg(gpa, asset, err) };
    };
    defer sys.close(in_fd);

    var rbuf: [1 << 16]u8 = undefined;
    var reader = FdReader.init(in_fd, &rbuf);
    const xz_buf = try gpa.alloc(u8, 1 << 16);
    var xz = std.compress.xz.Decompress.init(&reader.interface, gpa, xz_buf) catch |err| {
        gpa.free(xz_buf);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: not xz: {s}", .{ asset, @errorName(err) }) };
    };
    defer xz.deinit();

    // Decompress the whole xz stream into a private tar, then walk it. The
    // xz reader's discard path panics, so padding has to be skipped on a
    // plain file reader.
    const tar_path = try std.fmt.allocPrint(gpa, "{s}.tar", .{asset});
    defer gpa.free(tar_path);
    const tar_fd = switch (try createNew(gpa, tar_path, 0o600)) {
        .err => |e| return .{ .err = e },
        .ok => |fd| fd,
    };
    defer sys.close(tar_fd);
    {
        var chunk: [1 << 16]u8 = undefined;
        while (true) {
            const n = xz.reader.readSliceShort(&chunk) catch |err| {
                const why = if (xz.err) |e| @errorName(e) else @errorName(err);
                return .{ .err = try std.fmt.allocPrint(gpa, "{s}: not xz: {s}", .{ asset, why }) };
            };
            if (n == 0) break;
            sys.writeAll(tar_fd, chunk[0..n]) catch |err| {
                return .{ .err = try pathMsg(gpa, tar_path, err) };
            };
        }
        sys.fsync(tar_fd) catch |err| {
            return .{ .err = try pathMsg(gpa, tar_path, err) };
        };
        const off = linux.lseek(tar_fd, 0, linux.SEEK.SET);
        if (linux.errno(off) != .SUCCESS) {
            const inner = try eb.formatErrno(gpa, linux.errno(off));
            defer gpa.free(inner);
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ tar_path, inner }) };
        }
    }

    var tbuf: [1 << 16]u8 = undefined;
    var tar_reader = FdReader.init(tar_fd, &tbuf);
    var name_buf: [4096]u8 = undefined;
    var link_buf: [4096]u8 = undefined;
    var it = std.tar.Iterator.init(&tar_reader.interface, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });
    while (it.next() catch |err| {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: not a tar archive: {s}", .{ asset, @errorName(err) }) };
    }) |file| {
        if (!std.mem.eql(u8, file.name, member)) continue;
        if (file.kind != .file) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s}: {s} is not a regular file", .{ asset, member }) };
        }
        const out = switch (try createNew(gpa, to, 0o600)) {
            .err => |e| return .{ .err = e },
            .ok => |fd| fd,
        };
        defer sys.close(out);
        var obuf: [1 << 16]u8 = undefined;
        var ow = FdWriter.init(out, &obuf);
        it.streamRemaining(file, &ow.interface) catch {
            return .{ .err = try pathMsg(gpa, to, ow.err) };
        };
        ow.interface.flush() catch {
            return .{ .err = try pathMsg(gpa, to, ow.err) };
        };
        sys.fsync(out) catch |err| {
            return .{ .err = try pathMsg(gpa, to, err) };
        };
        return .{ .ok = {} };
    }
    return .{ .err = try std.fmt.allocPrint(gpa, "{s}: has no {s}", .{ asset, member }) };
}

fn versionOk(gpa: Allocator, path: []const u8, version: []const u8) Allocator.Error!Fail {
    const abs = if (path.len > 0 and path[0] == '/')
        try gpa.dupe(u8, path)
    else
        fsx.absPath(gpa, path) catch |err| {
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s} --version: {s}", .{ path, @errorName(err) }) };
        };
    defer gpa.free(abs);
    const argv = [_][]const u8{ abs, "--version" };
    const ran = zc.proc.run(gpa, abs, &argv, currentEnvp(), .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 0,
        .timeout_ms = null,
        .new_session = false,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const inner = if (asSys(err)) |se| try eb.formatOsError(gpa, se) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s} --version: {s}", .{ path, inner }) };
    };
    defer ran.deinit(gpa);
    const ok = ran.term == .exited and ran.term.exited == 0 and std.mem.indexOf(u8, ran.stdout, version) != null;
    if (ok) return .{ .ok = {} };
    const status = try statusText(gpa, ran.term);
    defer gpa.free(status);
    const shown = trimAscii(ran.stdout);
    return .{ .err = try std.fmt.allocPrint(gpa, "{s} --version exited {s} and printed `{s}`, not version {s}", .{ path, status, shown, version }) };
}

fn asSys(err: zc.proc.Error) ?sys.Error {
    return switch (err) {
        error.OutOfMemory, error.StreamTooLong, error.TimedOut, error.Canceled, error.NotAbsolute => null,
        else => |e| e,
    };
}

fn currentEnvp() zc.proc.Envp {
    return @ptrCast(c.environ);
}

const c = struct {
    extern "c" var environ: [*:null]?[*:0]u8;
};

const FdReader = struct {
    fd: sys.fd_t,
    interface: std.Io.Reader,
    failed: bool = false,

    fn init(fd: sys.fd_t, buf: []u8) FdReader {
        return .{
            .fd = fd,
            .interface = .{
                .vtable = &.{ .stream = streamFn },
                .buffer = buf,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FdReader = @fieldParentPtr("interface", r);
        const buf = limit.slice(try w.writableSliceGreedy(1));
        const n = sys.read(self.fd, buf) catch {
            self.failed = true;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

const FdWriter = struct {
    fd: sys.fd_t,
    interface: std.Io.Writer,
    err: sys.Error = error.Unexpected,

    fn init(fd: sys.fd_t, buf: []u8) FdWriter {
        return .{
            .fd = fd,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
                .end = 0,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FdWriter = @fieldParentPtr("interface", w);
        if (w.end > 0) {
            sys.writeAll(self.fd, w.buffer[0..w.end]) catch |err| {
                self.err = err;
                return error.WriteFailed;
            };
            w.end = 0;
        }
        var consumed: usize = 0;
        if (data.len == 0) return 0;
        for (data[0 .. data.len - 1]) |chunk| {
            sys.writeAll(self.fd, chunk) catch |err| {
                self.err = err;
                return error.WriteFailed;
            };
            consumed += chunk.len;
        }
        const last = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            sys.writeAll(self.fd, last) catch |err| {
                self.err = err;
                return error.WriteFailed;
            };
            consumed += last.len;
        }
        return consumed;
    }
};

fn copyFd(from: sys.fd_t, to: sys.fd_t) sys.Error!void {
    var buf: [1 << 16]u8 = undefined;
    while (true) {
        const n = try sys.read(from, &buf);
        if (n == 0) return;
        try sys.writeAll(to, buf[0..n]);
    }
}

fn mkdirOne(path: []const u8, mode: linux.mode_t) sys.Error!void {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zbuf, path);
    _ = sys.call(linux.mkdirat, .{ fsx.cwd, z.ptr, mode }) catch |err| switch (err) {
        error.Exists => {
            const st = try fsx.statAt(fsx.cwd, path, false);
            if (!st.isDir()) return error.NotDir;
        },
        else => return err,
    };
}

fn mkdirAll(path: []const u8, mode: linux.mode_t) sys.Error!void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    if (fsx.statAt(fsx.cwd, path, true)) |st| {
        if (st.isDir()) return;
        return error.NotDir;
    } else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0 and !std.mem.eql(u8, parent, path)) try mkdirAll(parent, mode);
    }
    mkdirOne(path, mode) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
}

fn pathMsg(gpa: Allocator, path: []const u8, err: sys.Error) Allocator.Error![]u8 {
    const inner = try eb.formatOsError(gpa, err);
    defer gpa.free(inner);
    return std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, inner });
}

fn hex32(digest: [32]u8) [64]u8 {
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

fn listHas(list: []const []const u8, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn trimAscii(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and isAsciiWs(s[a])) a += 1;
    while (b > a and isAsciiWs(s[b - 1])) b -= 1;
    return s[a..b];
}

fn isAsciiWs(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

fn statusText(gpa: Allocator, term: zc.proc.Term) Allocator.Error![]u8 {
    return switch (term) {
        .exited => |code| try std.fmt.allocPrint(gpa, "exit status: {d}", .{code}),
        .signaled => |sig| try std.fmt.allocPrint(gpa, "signal: {d}", .{sig}),
    };
}

test "asset name is the last path part" {
    try std.testing.expectEqualStrings("tool-asset", assetName("https://example.invalid/v1/tool-asset?x=1#y"));
    try std.testing.expectEqualStrings("tool-asset", assetName("tool-asset"));
}

test "program digest falls back to the asset pin" {
    const plain = InstallTool{ .name = "t", .version = "1", .url = "https://e/a", .sha256 = "abc" };
    try std.testing.expectEqualStrings("abc", programDigest(&plain));
    const pinned = InstallTool{ .name = "t", .version = "1", .url = "https://e/a", .sha256 = "abc", .program_sha256 = "def" };
    try std.testing.expectEqualStrings("def", programDigest(&pinned));
}

test "selected rejects a name the table does not have" {
    const gpa = std.testing.allocator;
    const tools = [_]InstallTool{
        .{ .name = "tool", .version = "1", .url = "https://e/a", .sha256 = "ab" },
    };
    const inst = Install{ .root = "/r", .tools = &tools };
    const only = [_][]const u8{"other"};
    const got = try selected(gpa, &inst, &only);
    switch (got) {
        .ok => return error.UnexpectedOk,
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "--tool other: [[install.tools]] has no such name") != null);
        },
    }
}

test "verify names a missing program" {
    const gpa = std.testing.allocator;
    const table = [_]InstallTool{
        .{ .name = "tool", .version = "1.2.3", .url = "https://e/a", .sha256 = "ab" },
    };
    const tools = [_]*const InstallTool{&table[0]};
    const inst = Install{ .root = "/no/such/install-root", .tools = &table };
    const bad = try verify(gpa, &inst, &tools);
    defer {
        for (bad) |m| gpa.free(m);
        gpa.free(bad);
    }
    try std.testing.expect(bad.len == 1);
    try std.testing.expect(std.mem.indexOf(u8, bad[0], "tool 1.2.3:") != null);
}

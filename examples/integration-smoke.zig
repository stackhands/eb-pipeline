//! The integration smoke of the published stackhands tools.
//!
//! GitHub Actions mounts EESSI before this program, with eessi/github-action-eessi.
//! On a host with no mount, and outside GitHub Actions, an installed apptainer runs this program inside the EESSI client image.
//! That re-exec fusemounts software.eessi.io.
//! A missing apptainer fails the run before that re-exec and before the tool download.
//! The client image includes curl and has no xz, so that download and its extraction run on the host.
//! Set SMOKE_EESSI_VIA=host to refuse that re-exec.
//! The default, and SMOKE_EESSI_VIA=apptainer, take that path when the init file is not readable.
//! A SMOKE_EESSI_VIA value other than host or apptainer fails when the init file is not readable.
//! CVMFS_HTTP_PROXY is bind-mounted into the client configuration when it is set.
//! Otherwise, http_proxy or HTTP_PROXY is bind-mounted when one of those is set.
//! A host with none of those variables keeps the image configuration.
//! The assignment is single-quoted, because CernVM-FS sources the proxy file with /bin/sh.
//! The run fails on a newline, a carriage return, a single quote, or a tab.
//! BashOptionsManager prints the value with an unquoted echo.
//! That echo drops a leading or trailing space or tab and collapses an interior run of spaces or tabs to one space.
//! An asterisk, a question mark, or an opening bracket expands when a file name in a parsed config directory matches.
//! The run fails on those bytes.
//! A first word that is a dash followed only by n, e, and E is an echo flag.
//! Echo drops every leading word of that form.
//! Echo prints the words after the last dropped word.
//! In the dropped words, e turns backslash escapes on, E turns them off, and the last of those letters wins.
//! When a dropped word contains n, echo adds no newline after the printed words.
//! With escapes on, backslash-c ends the output and adds no newline.
//! When the echoed output contains a newline, cvmfs2 -o parse keeps the first line.
//! An empty first line leaves the value empty.
//! When the echoed output has no newline, cvmfs2 -o parse waits.
//! When no word remains and no dropped word contains n, echo leaves the value empty.
//! eessi.io.conf stores DIRECT when the value is empty and the client profile is single.
//! Parsing replaces @fqrn@ with the fully qualified repository name and @org@ with the unqualified repository name.
//! The run fails on those two templates.
//! One internal space stays allowed, because that echo keeps a single space.
//! A rejected proxy value fails the run before the tool download.
//! The container home is set with --home.
//! Apptainer 1.6 ignores --env HOME.
//! A colon in the home path fails the run, because Apptainer treats --home as a source and destination pair.
//! A relative home path is resolved against the working directory.
//! A newline or a carriage return in the home path fails the run.
//! An empty or unset HOME uses /tmp.
//!
//! SMOKE_WORK is the directory for downloads, the prefix and the logs.
//! SMOKE_EESSI_VERSION defaults to 2026.06, the stack eb-local 3.x extends.
//!
//! EESSI's init is a Bash program of EESSI's own.
//! This program hands that file to bash and reads back the environment the init leaves.
//! The SmokeStamp payload stays shell text, because the installed program is a shell script.

const std = @import("std");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;

const default_eessi_version = "2026.06";
const client_image = "docker://ghcr.io/eessi/client:rocky8";
const eessi_fuse = "container:cvmfs2 software.eessi.io /cvmfs/software.eessi.io";
const cvmfs_proxy_dest = "/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf";
const published_tools = [_][]const u8{ "eessi-arch-guard", "eb-local", "eb-keep-logs", "eb-staged-rebuild", "eb-pipeline", "eb-stack" };

const Ran = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

const Smoke = struct {
    a: Allocator,
    io: Io,
    env: *EnvMap,
    self_exe: []const u8,
    step_name: []const u8 = "start",
    work: []const u8 = "",

    fn out(self: *Smoke, comptime fmt: []const u8, args: anytype) void {
        _ = self;
        writeFd(1, fmt, args);
    }

    fn err(self: *Smoke, comptime fmt: []const u8, args: anytype) void {
        _ = self;
        writeFd(2, fmt, args);
    }

    fn say(self: *Smoke, comptime fmt: []const u8, args: anytype) void {
        self.out(fmt ++ "\n", args);
    }

    fn step(self: *Smoke, name: []const u8) void {
        self.step_name = name;
        self.out("\n== {s} ==\n", .{name});
    }

    fn fail(self: *Smoke, code: u8) noreturn {
        self.err("integration smoke failed during: {s} (exit {d})\n", .{ self.step_name, code });
        std.process.exit(code);
    }

    fn get(self: *Smoke, name: []const u8) ?[]const u8 {
        return self.env.get(name);
    }

    fn set(self: *Smoke, name: []const u8, value: []const u8) void {
        self.env.put(name, value) catch self.fail(1);
    }

    fn unset(self: *Smoke, name: []const u8) void {
        _ = self.env.swapRemove(name);
    }

    fn format(self: *Smoke, comptime text: []const u8, args: anytype) []u8 {
        return std.fmt.allocPrint(self.a, text, args) catch self.fail(1);
    }

    fn path(self: *Smoke, rel: []const u8) []u8 {
        return self.format("{s}/{s}", .{ self.work, rel });
    }

    fn mkdirp(self: *Smoke, dir: []const u8) void {
        Io.Dir.cwd().createDirPath(self.io, dir) catch self.fail(1);
    }

    fn writeFile(self: *Smoke, file: []const u8, data: []const u8) void {
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = file, .data = data }) catch self.fail(1);
    }

    fn readFile(self: *Smoke, file: []const u8) []u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, file, self.a, .limited(64 << 20)) catch self.fail(1);
    }

    fn appendFile(self: *Smoke, file: []const u8, data: []const u8) void {
        const z = self.a.dupeSentinel(u8, file, 0) catch self.fail(1);
        const fd = linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true }, 0o644);
        if (linux.errno(fd) != .SUCCESS) self.fail(1);
        const handle: i32 = @intCast(fd);
        defer _ = linux.close(handle);
        var rest = data;
        while (rest.len > 0) {
            const n = linux.write(handle, rest.ptr, rest.len);
            if (linux.errno(n) != .SUCCESS) self.fail(1);
            rest = rest[n..];
        }
    }

    fn chmod(self: *Smoke, file: []const u8, mode: linux.mode_t) void {
        const z = self.a.dupeSentinel(u8, file, 0) catch self.fail(1);
        if (linux.errno(linux.chmod(z.ptr, mode)) != .SUCCESS) self.fail(1);
    }

    fn which(self: *Smoke, name: []const u8) ?[]const u8 {
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            if (executable(self.a, name)) return name;
            return null;
        }
        const path_env = self.get("PATH") orelse "/usr/bin:/bin";
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            const base = if (dir.len == 0) "." else dir;
            const candidate = self.format("{s}/{s}", .{ base, name });
            if (executable(self.a, candidate)) return candidate;
        }
        return null;
    }

    fn resolve(self: *Smoke, argv0: []const u8) []const u8 {
        return self.which(argv0) orelse {
            self.err("{s}: command not found\n", .{argv0});
            self.fail(127);
        };
    }

    /// The child's streams stay attached to this process.
    fn call(self: *Smoke, argv: []const []const u8) u8 {
        const exe = self.resolve(argv[0]);
        var child = std.process.spawn(self.io, .{
            .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe } },
            .argv = argv,
            .environ_map = self.env,
        }) catch |e| {
            self.err("{s}: {s}\n", .{ argv[0], @errorName(e) });
            self.fail(127);
        };
        const term = child.wait(self.io) catch self.fail(1);
        return codeOf(term);
    }

    fn must(self: *Smoke, argv: []const []const u8) void {
        const code = self.call(argv);
        if (code != 0) self.fail(code);
    }

    /// Stdout and stderr are bounded so a tool cannot fill memory.
    fn capture(self: *Smoke, argv: []const []const u8) Ran {
        const exe = self.resolve(argv[0]);
        const ran = std.process.run(self.a, self.io, .{
            .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe } },
            .argv = argv,
            .environ_map = self.env,
            .stdout_limit = .limited(64 << 20),
            .stderr_limit = .limited(4 << 20),
        }) catch |e| {
            self.err("{s}: {s}\n", .{ argv[0], @errorName(e) });
            self.fail(127);
        };
        return .{ .code = codeOf(ran.term), .stdout = ran.stdout, .stderr = ran.stderr };
    }

    fn captureMust(self: *Smoke, argv: []const []const u8) Ran {
        const ran = self.capture(argv);
        if (ran.code != 0) {
            writeFd(2, "{s}", .{ran.stderr});
            self.fail(ran.code);
        }
        return ran;
    }

    fn command(self: *Smoke, argv0: []const u8, rest: []const []const u8) []const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        list.append(self.a, argv0) catch self.fail(1);
        list.appendSlice(self.a, rest) catch self.fail(1);
        return list.items;
    }
};

fn codeOf(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |c| c,
        .signal => |s| @intCast(128 + @as(u32, @backingInt(s))),
        else => 255,
    };
}

fn writeFd(fd: i32, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch {
        const big = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
        writeAll(fd, big);
        return;
    };
    writeAll(fd, text);
}

fn writeAll(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        if (linux.errno(n) != .SUCCESS) return;
        rest = rest[n..];
    }
}

fn executable(a: Allocator, path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    defer a.free(z);
    if (linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.X_OK, 0)) != .SUCCESS) return false;
    return true;
}

fn readable(a: Allocator, path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    defer a.free(z);
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.R_OK, 0)) == .SUCCESS;
}

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn chomp(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "\n");
}

// ---- machine ----

pub fn machineOf(m: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, m, "x86_64") or std.mem.eql(u8, m, "aarch64")) return m;
    if (std.mem.eql(u8, m, "arm64")) return "aarch64";
    return null;
}

/// stepMayFollow compares these positions.
pub const SmokeStep = enum(u8) {
    download = 0,
    load_eessi = 1,
    guard = 2,
    prepare = 3,
    stamp = 4,
    failed = 5,
    rotate = 6,
    staged = 7,
    plan = 8,
    cvmfs = 9,
    done = 10,
};

pub fn stepMayFollow(earlier: SmokeStep, later: SmokeStep) bool {
    return @backingInt(earlier) < @backingInt(later);
}

fn machine(s: *Smoke) []const u8 {
    var uts: linux.utsname = undefined;
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) {
        s.err("uname failed\n", .{});
        s.fail(1);
    }
    const m = std.mem.sliceTo(&uts.machine, 0);
    const accepted = machineOf(m) orelse {
        s.err("unsupported machine {s}\n", .{m});
        std.process.exit(2);
    };
    return s.a.dupe(u8, accepted) catch s.fail(1);
}

// ---- release assets ----

pub const Release = struct {
    tag: []const u8,
    asset: []const u8,
    asset_url: []const u8,
    checksum: []const u8,
    checksum_url: []const u8,
};

pub const PickError = error{ NoAsset, NoChecksum, BadRelease };

fn assetUrl(assets: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = assets.get(name) orelse return null;
    return switch (v) {
        .string => |t| t,
        else => null,
    };
}

fn sortedNames(a: Allocator, assets: std.json.ObjectMap) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = assets.iterator();
    while (it.next()) |entry| try names.append(a, entry.key_ptr.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '[');
    for (names.items, 0..) |n, i| {
        if (i > 0) try buf.appendSlice(a, ", ");
        try buf.append(a, '\'');
        try buf.appendSlice(a, n);
        try buf.append(a, '\'');
    }
    try buf.append(a, ']');
    return buf.items;
}

/// Prefer the musl asset, and for eb-stack the eb_stack archive, then the matching checksum file.
pub fn pickRelease(a: Allocator, repo: []const u8, arch: []const u8, body: []const u8, why: *[]const u8) PickError!Release {
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch {
        why.* = "the release document is not JSON";
        return error.BadRelease;
    };
    if (doc != .object) {
        why.* = "the release document is not an object";
        return error.BadRelease;
    }
    const tag_v = doc.object.get("tag_name") orelse {
        why.* = "the release document has no tag_name";
        return error.BadRelease;
    };
    if (tag_v != .string) {
        why.* = "the release tag_name is not a string";
        return error.BadRelease;
    }
    const list_v = doc.object.get("assets") orelse {
        why.* = "the release document has no assets";
        return error.BadRelease;
    };
    if (list_v != .array) {
        why.* = "the release assets are not a list";
        return error.BadRelease;
    }
    var assets: std.json.ObjectMap = .empty;
    for (list_v.array.items) |item| {
        if (item != .object) continue;
        const name = item.object.get("name") orelse continue;
        const url = item.object.get("browser_download_url") orelse continue;
        if (name != .string or url != .string) continue;
        assets.put(a, name.string, url) catch return error.BadRelease;
    }
    const musl = std.fmt.allocPrint(a, "{s}-unknown-linux-musl", .{arch}) catch return error.BadRelease;
    const gnu = std.fmt.allocPrint(a, "{s}-unknown-linux-gnu", .{arch}) catch return error.BadRelease;
    const zig_target = std.fmt.allocPrint(a, "{s}-linux-musl", .{arch}) catch return error.BadRelease;

    var asset: []const u8 = "";
    if (std.mem.eql(u8, repo, "eb-stack")) {
        const first = std.fmt.allocPrint(a, "eb_stack-{s}.tar.xz", .{musl}) catch return error.BadRelease;
        const second = std.fmt.allocPrint(a, "eb_stack-{s}.tar.xz", .{gnu}) catch return error.BadRelease;
        if (assetUrl(assets, first) != null) {
            asset = first;
        } else if (assetUrl(assets, second) != null) {
            asset = second;
        } else {
            const names = sortedNames(a, assets) catch return error.BadRelease;
            why.* = std.fmt.allocPrint(a, "no eb-stack archive for {s} in {s}", .{ arch, names }) catch return error.BadRelease;
            return error.NoAsset;
        }
    } else if (std.mem.eql(u8, repo, "eb-pipeline")) {
        const name = std.fmt.allocPrint(a, "eb-pipeline-{s}.tar.xz", .{musl}) catch return error.BadRelease;
        if (assetUrl(assets, name) == null) {
            const names = sortedNames(a, assets) catch return error.BadRelease;
            why.* = std.fmt.allocPrint(a, "no eb-pipeline archive for {s} in {s}", .{ arch, names }) catch return error.BadRelease;
            return error.NoAsset;
        }
        asset = name;
    } else {
        const prefix = std.fmt.allocPrint(a, "{s}-", .{repo}) catch return error.BadRelease;
        const suffix = std.fmt.allocPrint(a, "-{s}", .{zig_target}) catch return error.BadRelease;
        var found: std.ArrayList([]const u8) = .empty;
        var it = assets.iterator();
        while (it.next()) |entry| {
            const n = entry.key_ptr.*;
            if (std.mem.startsWith(u8, n, prefix) and std.mem.endsWith(u8, n, suffix) and std.mem.indexOf(u8, n, ".cdx") == null) {
                found.append(a, n) catch return error.BadRelease;
            }
        }
        if (found.items.len != 1) {
            var shown: std.ArrayList(u8) = .empty;
            shown.append(a, '[') catch return error.BadRelease;
            for (found.items, 0..) |n, i| {
                if (i > 0) shown.appendSlice(a, ", ") catch return error.BadRelease;
                shown.append(a, '\'') catch return error.BadRelease;
                shown.appendSlice(a, n) catch return error.BadRelease;
                shown.append(a, '\'') catch return error.BadRelease;
            }
            shown.append(a, ']') catch return error.BadRelease;
            why.* = std.fmt.allocPrint(a, "expected one {s} binary for {s}, found {s}", .{ repo, zig_target, shown.items }) catch return error.BadRelease;
            return error.NoAsset;
        }
        asset = found.items[0];
    }
    const own = std.fmt.allocPrint(a, "{s}.sha256", .{asset}) catch return error.BadRelease;
    var checksum: ?[]const u8 = null;
    for ([_][]const u8{ own, "SHA256SUMS", "sha256.sum" }) |candidate| {
        if (assetUrl(assets, candidate) != null) {
            checksum = candidate;
            break;
        }
    }
    const sum = checksum orelse {
        why.* = std.fmt.allocPrint(a, "no checksum asset next to {s}", .{asset}) catch return error.BadRelease;
        return error.NoChecksum;
    };
    return .{
        .tag = tag_v.string,
        .asset = asset,
        .asset_url = assetUrl(assets, asset).?,
        .checksum = sum,
        .checksum_url = assetUrl(assets, sum).?,
    };
}

/// sha256sum writes either two spaces or a space and a star before the name.
pub fn checksumFor(sums: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const h = fields.next() orelse continue;
        var n = fields.next() orelse continue;
        if (n.len > 0 and n[0] == '*') n = n[1..];
        if (std.mem.eql(u8, n, name)) return h;
    }
    return null;
}

/// A --version line prints extra words around the three-part number.
pub fn dottedVersion(text: []const u8) ?[]const u8 {
    const first_line = if (std.mem.indexOfScalar(u8, text, '\n')) |i| text[0..i] else text;
    var i: usize = 0;
    while (i < first_line.len) : (i += 1) {
        if (!std.ascii.isDigit(first_line[i])) continue;
        if (i > 0 and std.ascii.isDigit(first_line[i - 1])) continue;
        var j = i;
        var parts: usize = 0;
        var ok = true;
        while (parts < 3) : (parts += 1) {
            const start = j;
            while (j < first_line.len and std.ascii.isDigit(first_line[j])) j += 1;
            if (j == start) {
                ok = false;
                break;
            }
            if (parts < 2) {
                if (j >= first_line.len or first_line[j] != '.') {
                    ok = false;
                    break;
                }
                j += 1;
            }
        }
        if (ok) return first_line[i..j];
    }
    return null;
}

// ---- the guard's shell text ----

pub const GuardLine = union(enum) {
    none,
    export_line: struct { name: []const u8, value: []const u8 },
    unset_line: []const u8,
    other: []const u8,
};

/// eessi-arch-guard prints shell assignments, and this reads one shell word of that text.
pub fn shellWord(a: Allocator, text: []const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\'') {
            i += 1;
            while (i < text.len and text[i] != '\'') : (i += 1) out.append(a, text[i]) catch return null;
            if (i >= text.len) return null;
            i += 1;
        } else if (c == '"') {
            i += 1;
            while (i < text.len and text[i] != '"') : (i += 1) {
                if (text[i] == '\\' and i + 1 < text.len and (text[i + 1] == '"' or text[i + 1] == '\\' or text[i + 1] == '$' or text[i + 1] == '`')) {
                    i += 1;
                }
                out.append(a, text[i]) catch return null;
            }
            if (i >= text.len) return null;
            i += 1;
        } else if (c == '\\') {
            if (i + 1 >= text.len) return null;
            out.append(a, text[i + 1]) catch return null;
            i += 2;
        } else if (c == ' ') {
            break;
        } else {
            out.append(a, c) catch return null;
            i += 1;
        }
    }
    return out.items;
}

pub fn guardLine(a: Allocator, line: []const u8) GuardLine {
    if (line.len == 0) return .none;
    if (std.mem.startsWith(u8, line, "export ")) {
        const rest = line["export ".len..];
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return .{ .other = line };
        const name = rest[0..eq];
        const value = shellWord(a, rest[eq + 1 ..]) orelse return .{ .other = line };
        return .{ .export_line = .{ .name = name, .value = value } };
    }
    if (std.mem.startsWith(u8, line, "unset ")) {
        return .{ .unset_line = std.mem.trim(u8, line["unset ".len..], " ") };
    }
    return .{ .other = line };
}

// ---- the stub cvmfs_server ----

pub const StubCall = enum { list, transaction, publish, abort, unknown };

/// The calls that a passing eb-cvmfs run records against the stub.
pub const stub_trace = "list\ntransaction repo.example\nsync --marker\npublish repo.example\n";

pub fn stubCall(op: []const u8) StubCall {
    if (std.mem.eql(u8, op, "list")) return .list;
    if (std.mem.eql(u8, op, "transaction")) return .transaction;
    if (std.mem.eql(u8, op, "publish")) return .publish;
    if (std.mem.eql(u8, op, "abort")) return .abort;
    return .unknown;
}

fn appendCalls(s: *Smoke, calls: []const u8, text: []const u8) void {
    s.appendFile(calls, text);
}

fn runStub(s: *Smoke, argv: []const []const u8, sync: bool) u8 {
    const calls = s.get("CALLS") orelse return 1;
    var line: std.ArrayList(u8) = .empty;
    if (sync) line.appendSlice(s.a, "sync ") catch return 1;
    for (argv[1..], 0..) |arg, i| {
        if (i > 0) line.append(s.a, ' ') catch return 1;
        line.appendSlice(s.a, arg) catch return 1;
    }
    line.append(s.a, '\n') catch return 1;
    appendCalls(s, calls, line.items);
    if (sync) return 0;
    const op = if (argv.len > 1) argv[1] else "";
    switch (stubCall(op)) {
        .list => {
            const repo = s.get("REPOSITORY") orelse "";
            const busy = s.get("STUB_IN_TRANSACTION") orelse "";
            if (busy.len > 0) {
                s.say("{s} (stratum0 / local) - in transaction", .{repo});
            } else {
                s.say("{s} (stratum0 / local) - healthy", .{repo});
            }
            return 0;
        },
        .transaction, .publish, .abort => return 0,
        .unknown => return 99,
    }
}

fn dumpEnv(s: *Smoke) u8 {
    var it = s.env.iterator();
    while (it.next()) |entry| {
        s.out("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
        writeAll(1, &[_]u8{0});
    }
    return 0;
}

// ---- EESSI ----

/// Bash sources EESSI's init, and when asked also loads EasyBuild, then this program keeps that environment.
fn loadEessi(s: *Smoke, init: []const u8, load_easybuild: bool) void {
    const script = if (load_easybuild)
        "set +u; source \"$1\" >&2 || exit $?; module load EasyBuild >&2 || exit $?; exec \"$2\" __env0"
    else
        "set +u; source \"$1\" >&2 || exit $?; exec \"$2\" __env0";
    const ran = s.capture(&.{ "bash", "--noprofile", "--norc", "-c", script, "integration-smoke", init, s.self_exe });
    if (ran.code != 0) {
        writeFd(2, "{s}", .{ran.stderr});
        s.fail(ran.code);
    }
    // Refill the process map in place. The runtime frees it after main returns.
    // A replacement allocated by the arena makes that free use a dead allocator.
    s.env.clearRetainingCapacity();
    var it = std.mem.splitScalar(u8, ran.stdout, 0);
    while (it.next()) |kv| {
        if (kv.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        s.env.put(kv[0..eq], kv[eq + 1 ..]) catch s.fail(1);
    }
}

fn applyGuard(s: *Smoke, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        switch (guardLine(s.a, line)) {
            .none => {},
            .export_line => |e| s.set(e.name, e.value),
            .unset_line => |name| s.unset(name),
            .other => |other| s.say("arch-guard: {s}", .{other}),
        }
    }
}

// ---- downloads ----

fn fetch(s: *Smoke, url: []const u8, dest: []const u8) void {
    s.must(&.{ "curl", "--retry", "5", "--retry-delay", "2", "--fail", "--silent", "--show-error", "--location", "--output", dest, url });
}

fn sha256File(s: *Smoke, file: []const u8) [64]u8 {
    const bytes = s.readFile(file);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn verifyChecksum(s: *Smoke, file: []const u8, sums: []const u8) void {
    const base = std.fs.path.basename(file);
    const sums_text = s.readFile(sums);
    const hash = checksumFor(sums_text, base) orelse {
        s.err("checksum file {s} has no entry for {s}\n", .{ sums, base });
        s.fail(1);
    };
    const got = sha256File(s, file);
    if (!std.mem.eql(u8, &got, hash)) {
        s.err("checksum mismatch for {s}\n  expected {s}\n  got      {s}\n", .{ base, hash, &got });
        s.fail(1);
    }
    s.say("checksum ok: {s}", .{base});
}

fn installTool(s: *Smoke, repo: []const u8, arch: []const u8, bindir: []const u8, cache: []const u8) void {
    const url = s.format("https://api.github.com/repos/stackhands/{s}/releases/latest", .{repo});
    const doc_path = s.format("{s}/{s}.release.json", .{ cache, repo });
    fetch(s, url, doc_path);
    var why: []const u8 = "";
    const rel = pickRelease(s.a, repo, arch, s.readFile(doc_path), &why) catch {
        s.err("{s}\n", .{why});
        s.fail(1);
    };
    s.say("{s} {s} ({s})", .{ repo, rel.tag, rel.asset });
    s.appendFile(s.format("{s}/versions.txt", .{cache}), s.format("{s} {s}\n", .{ repo, rel.tag }));
    const asset_file = s.format("{s}/{s}", .{ cache, rel.asset });
    const sum_file = s.format("{s}/{s}", .{ cache, rel.checksum });
    fetch(s, rel.asset_url, asset_file);
    fetch(s, rel.checksum_url, sum_file);
    verifyChecksum(s, asset_file, sum_file);
    if (std.mem.endsWith(u8, rel.asset, ".tar.xz")) {
        s.must(&.{ "tar", "-xJf", asset_file, "-C", cache });
    } else {
        const dest = s.format("{s}/{s}", .{ bindir, repo });
        Io.Dir.copyFileAbsolute(asset_file, dest, s.io, .{ .replace = true }) catch s.fail(1);
        s.chmod(dest, 0o755);
    }
}

const linked_tools = [_][]const u8{ "eb-pipeline", "eb-cvmfs", "eb-stack", "eb-test-map", "eb-junit", "eb-retry-list", "eb-shard-weights" };

fn reuseDownloaded(s: *Smoke, bindir: []const u8) bool {
    const inside = s.get("SMOKE_INSIDE_APPTAINER") orelse return false;
    if (inside.len == 0) return false;
    const flag = s.get("SMOKE_TOOLS_READY") orelse return false;
    if (!std.mem.eql(u8, flag, "1")) return false;
    for (published_tools) |tool| {
        if (!executable(s.a, s.format("{s}/{s}", .{ bindir, tool }))) return false;
    }
    return true;
}

fn ensureTools(s: *Smoke) void {
    const bindir = s.path("bin");
    const cache = s.path("cache");
    s.mkdirp(bindir);
    s.mkdirp(cache);
    if (reuseDownloaded(s, bindir)) {
        s.say("using the tools downloaded before the re-exec", .{});
    } else {
        s.step("download published releases");
        const arch = machine(s);
        s.writeFile(s.format("{s}/versions.txt", .{cache}), "");
        for (published_tools) |repo| installTool(s, repo, arch, bindir, cache);
        linkUnpacked(s, cache, bindir);
    }
    s.set("PATH", s.format("{s}:{s}", .{ bindir, s.get("PATH") orelse "" }));
    s.say("tools:", .{});
    for (published_tools) |t| {
        const found = s.which(t) orelse {
            s.err("{s}: command not found\n", .{t});
            s.fail(1);
        };
        s.say("{s}", .{found});
    }
    for (published_tools) |t| s.must(&.{ t, "--version" });
}

fn linkUnpacked(s: *Smoke, cache: []const u8, bindir: []const u8) void {
    var found: std.ArrayList([]const u8) = .empty;
    walkExecutables(s, cache, &found);
    for (found.items) |p| {
        const name = std.fs.path.basename(p);
        for (linked_tools) |tool| {
            if (std.mem.eql(u8, name, tool)) {
                const dest = s.format("{s}/{s}", .{ bindir, name });
                Io.Dir.copyFileAbsolute(p, dest, s.io, .{ .replace = true }) catch s.fail(1);
                s.chmod(dest, 0o755);
            }
        }
    }
}

fn walkExecutables(s: *Smoke, dir: []const u8, found: *std.ArrayList([]const u8)) void {
    var d = Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true }) catch return;
    defer d.close(s.io);
    var it = d.iterate();
    while (it.next(s.io) catch null) |entry| {
        const child = s.format("{s}/{s}", .{ dir, entry.name });
        if (entry.kind == .directory) {
            walkExecutables(s, child, found);
        } else if (entry.kind == .file) {
            const st = Io.Dir.cwd().statFile(s.io, child, .{ .follow_symlinks = false }) catch continue;
            if ((st.permissions.toMode() & 0o100) != 0) found.append(s.a, child) catch s.fail(1);
        }
    }
}

fn versionOf(s: *Smoke, bin: []const u8) []const u8 {
    const ran = s.captureMust(&.{ bin, "--version" });
    return dottedVersion(ran.stdout) orelse {
        s.err("{s} --version names no version\n", .{bin});
        s.fail(1);
    };
}

// ---- sources ----

const stamp_payload = "#!/bin/sh\nprintf \"stackhands-smoke\\n\"\n";

fn writeSources(s: *Smoke, src: []const u8, root: []const u8) void {
    s.mkdirp(src);
    s.mkdirp(s.format("{s}/s/smokestamp", .{root}));
    s.mkdirp(s.format("{s}/s/smokefail", .{root}));
    const payload = s.format("{s}/smoke-stamp", .{src});
    s.writeFile(payload, stamp_payload);
    s.chmod(payload, 0o755);
    const tar_stamp = s.format("{s}/SmokeStamp-1.0.tar.gz", .{src});
    const tar_fail = s.format("{s}/SmokeFail-1.0.tar.gz", .{src});
    s.must(&.{ "tar", "-C", src, "-czf", tar_stamp, "smoke-stamp" });
    Io.Dir.copyFileAbsolute(tar_stamp, tar_fail, s.io, .{ .replace = true }) catch s.fail(1);
    const sum = sha256File(s, tar_stamp);
    s.writeFile(s.format("{s}/s/smokestamp/SmokeStamp-1.0.eb", .{root}), s.format(
        \\easyblock = 'Binary'
        \\name = 'SmokeStamp'
        \\version = '1.0'
        \\homepage = 'https://example.org'
        \\description = "One-file install for the integration smoke test"
        \\toolchain = SYSTEM
        \\sources = ['SmokeStamp-1.0.tar.gz']
        \\checksums = ['{s}']
        \\# The Binary easyblock leaves an archive packed unless this is set.
        \\extract_sources = True
        \\install_cmds = [
        \\    'mkdir -p %(installdir)s/bin',
        \\    'cp smoke-stamp %(installdir)s/bin/smoke-stamp',
        \\    'chmod 755 %(installdir)s/bin/smoke-stamp',
        \\]
        \\sanity_check_paths = {{
        \\    'files': ['bin/smoke-stamp'],
        \\    'dirs': [],
        \\}}
        \\moduleclass = 'tools'
        \\
    , .{&sum}));
    s.writeFile(s.format("{s}/s/smokefail/SmokeFail-1.0.eb", .{root}), s.format(
        \\easyblock = 'Binary'
        \\name = 'SmokeFail'
        \\version = '1.0'
        \\homepage = 'https://example.org'
        \\description = "A build that fails, so its log can be kept"
        \\toolchain = SYSTEM
        \\sources = ['SmokeFail-1.0.tar.gz']
        \\checksums = ['{s}']
        \\extract_sources = True
        \\install_cmds = ['false']
        \\moduleclass = 'tools'
        \\
    , .{&sum}));
    s.say("source {s}", .{tar_stamp});
    s.say("source {s}", .{tar_fail});
}

const Site = struct {
    site: []const u8,
    lists: []const u8,
    target: []const u8,
    cpu: []const u8,
    prefix: []const u8,
    software: []const u8,
    modules: []const u8,
    stack: []const u8,
    keep: []const u8,
    staged: []const u8,
    easyconfigs: []const u8,
    scratch: []const u8,
    tmp: []const u8,
    build: []const u8,
    sources: []const u8,
    logs: []const u8,
    state: []const u8,
};

fn writeSite(s: *Smoke, w: Site) void {
    const stack_version = versionOf(s, w.stack);
    const keep_version = versionOf(s, w.keep);
    const staged_version = versionOf(s, w.staged);
    const eessi = s.get("EESSI_VERSION") orelse default_eessi_version;
    const body = s.format(
        \\schema_version = 1
        \\kind = "site"
        \\
        \\[site]
        \\name = "smoke"
        \\build_account = "smoke"
        \\stack_generation = "{s}"
        \\
        \\[site.tools.eb_stack]
        \\bin = "{s}"
        \\min_version = "{s}"
        \\
        \\[site.tools.eb_keep_logs]
        \\bin = "{s}"
        \\min_version = "{s}"
        \\
        \\[site.tools.eb_staged_rebuild]
        \\bin = "{s}"
        \\min_version = "{s}"
        \\
        \\[scheduler]
        \\kind = "local"
        \\
        \\[[targets]]
        \\name = "{s}"
        \\build_lists = ["smoke.list"]
        \\cpu_target = "{s}"
        \\site_prefix = "{s}"
        \\software_root = "{s}"
        \\modules_root = "{s}"
        \\default = true
        \\
        \\[filesystems]
        \\scratch = "{s}"
        \\tmp = "{s}"
        \\build_path = "{s}"
        \\source_paths = ["{s}"]
        \\install_root = "{s}"
        \\log_root = "{s}"
        \\
        \\[modules]
        \\init = ["EESSI/{s}"]
        \\
        \\[logs]
        \\keep_failed = true
        \\
        \\[logs.rotate]
        \\compress_after_days = 1
        \\delete_after_days = 7
        \\
        \\[rebuild]
        \\staged = true
        \\state_root = "{s}"
        \\backend = "installpath"
        \\
        \\[shards]
        \\count = 2
        \\easyconfigs = ["{s}"]
        \\
        \\[admission]
        \\enabled = false
        \\
        \\[licences]
        \\enabled = false
        \\
        \\[sources]
        \\enabled = false
        \\
    , .{ eessi, w.stack, stack_version, w.keep, keep_version, w.staged, staged_version, w.target, w.cpu, w.prefix, w.software, w.modules, w.scratch, w.tmp, w.build, w.sources, w.prefix, w.logs, eessi, w.state, w.easyconfigs });
    s.writeFile(w.site, body);
    s.writeFile(s.format("{s}/smoke.list", .{w.lists}), "SmokeStamp-1.0.eb\n");
}

/// stack shard exits 3 when it leaves the list unsharded, and eb-pipeline builds that list as one unit.
pub fn shardAccepted(status: u8) bool {
    return status == 0 or status == 3;
}

/// The plan stores the eb-stack stack shard command as argv on the planned shard phase.
pub fn shardArgv(a: Allocator, plan: []const u8) ?[]const []const u8 {
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, plan, .{}) catch return null;
    if (doc != .object) return null;
    const phases = doc.object.get("phases") orelse return null;
    if (phases != .array) return null;
    for (phases.array.items) |phase| {
        if (phase != .object) continue;
        const name = phase.object.get("name") orelse continue;
        const status = phase.object.get("status") orelse continue;
        if (name != .string or status != .string) continue;
        if (!std.mem.eql(u8, name.string, "shard") or !std.mem.eql(u8, status.string, "planned")) continue;
        const commands = phase.object.get("commands") orelse return null;
        if (commands != .array or commands.array.items.len == 0) return null;
        const first = commands.array.items[0];
        if (first != .object) return null;
        const argv = first.object.get("argv") orelse return null;
        if (argv != .array or argv.array.items.len == 0) return null;
        var out: std.ArrayList([]const u8) = .empty;
        for (argv.array.items) |part| {
            if (part != .string) return null;
            out.append(a, part.string) catch return null;
        }
        return out.items;
    }
    return null;
}

pub fn shellQuote(a: Allocator, word: []const u8) ![]u8 {
    var safe = word.len > 0;
    for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '@' or c == '%' or c == '+' or c == '=' or c == ':' or c == ',' or c == '.' or c == '/' or c == '-')) {
            safe = false;
            break;
        }
    }
    if (safe) return a.dupe(u8, word);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (word) |c| {
        if (c == '\'') {
            try out.appendSlice(a, "'\"'\"'");
        } else try out.append(a, c);
    }
    try out.append(a, '\'');
    return out.items;
}

fn joinQuoted(s: *Smoke, argv: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |part, i| {
        if (i > 0) out.append(s.a, ' ') catch s.fail(1);
        const q = shellQuote(s.a, part) catch s.fail(1);
        out.appendSlice(s.a, q) catch s.fail(1);
    }
    return out.items;
}

// ---- apptainer ----

pub const ProxyPick = union(enum) {
    none,
    ok: []const u8,
    rejected,
};

fn classifyProxy(value: []const u8) ProxyPick {
    if (value.len == 0) return .none;
    // proxyConfText writes the value raw inside single quotes.
    // An unmatched quote makes cvmfs2 -o parse wait.
    // Matched raw quotes inside one shell word are removed.
    // Literal pieces of that word are joined.
    // An unquoted dollar sign, command substitution, or backtick in that word is expanded.
    // An unquoted space or tab ends the word, and the next word runs as a command.
    // A special builtin keeps the assignment.
    // An ordinary command leaves the shell variable unchanged.
    // An unquoted semicolon keeps the assignment and runs the following command.
    // cvmfs2 -o parse keeps the first line of the shell stdout.
    // Command output with no newline stays in front of the echoed value.
    // If the shell exits before any newline, parse keeps the bytes already written.
    // BashOptionsManager prints the value with an unquoted echo.
    // That echo drops a leading or trailing space or tab and collapses an interior run of spaces or tabs to one space.
    // An asterisk, a question mark, or an opening bracket expands when a file name in a parsed config directory matches.
    // The run fails on those bytes.
    // A first word that is a dash followed only by n, e, and E is an echo flag.
    // Echo drops every leading word of that form.
    // Echo prints the words after the last dropped word.
    // In the dropped words, e turns backslash escapes on, E turns them off, and the last of those letters wins.
    // When a dropped word contains n, echo adds no newline after the printed words.
    // With escapes on, backslash-c ends the output and adds no newline.
    // When the echoed output contains a newline, cvmfs2 -o parse keeps the first line.
    // An empty first line leaves the value empty.
    // When the echoed output has no newline, cvmfs2 -o parse waits.
    // When no word remains and no dropped word contains n, echo leaves the value empty.
    // eessi.io.conf stores DIRECT when the value is empty and the client profile is single.
    // Parsing replaces @fqrn@ with the fully qualified repository name and @org@ with the unqualified repository name.
    // The run fails on those two templates.
    if (std.mem.indexOfAny(u8, value, "\n\r'\t*?[") != null) return .rejected;
    if (value[0] == ' ' or value[value.len - 1] == ' ') return .rejected;
    if (std.mem.indexOf(u8, value, "  ") != null) return .rejected;
    const end = std.mem.indexOfScalar(u8, value, ' ') orelse value.len;
    if (echoFlag(value[0..end])) return .rejected;
    if (proxyTemplateRewritten(value)) return .rejected;
    return .{ .ok = value };
}

fn echoFlag(word: []const u8) bool {
    if (word.len < 2 or word[0] != '-') return false;
    for (word[1..]) |byte| {
        if (byte != 'n' and byte != 'e' and byte != 'E') return false;
    }
    return true;
}

// ParseString replaces a paired @fqrn@ or @org@ after the unquoted echo.
// The name is the text between one @ and the next, so an empty pair stays.
fn proxyTemplateRewritten(value: []const u8) bool {
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] != '@') {
            i += 1;
            continue;
        }
        const start = i + 1;
        const close = std.mem.indexOfScalar(u8, value[start..], '@') orelse return false;
        const name = value[start .. start + close];
        if (std.mem.eql(u8, name, "fqrn") or std.mem.eql(u8, name, "org")) return true;
        i = start + close + 1;
    }
    return false;
}

/// CernVM-FS sources the client configuration with /bin/sh.
/// Single quotes keep `$`, backticks, and backslashes literal.
fn proxyConfText(a: Allocator, value: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "CVMFS_HTTP_PROXY='{s}'\n", .{value});
}

/// CernVM-FS does not read http_proxy. Prefer an explicit CVMFS_HTTP_PROXY.
pub fn hostCvmfsProxy(cvmfs: ?[]const u8, http_lower: ?[]const u8, http_upper: ?[]const u8) ProxyPick {
    if (cvmfs) |value| {
        const pick = classifyProxy(value);
        if (pick != .none) return pick;
    }
    if (http_lower) |value| {
        const pick = classifyProxy(value);
        if (pick != .none) return pick;
    }
    if (http_upper) |value| {
        const pick = classifyProxy(value);
        if (pick != .none) return pick;
    }
    return .none;
}

fn maybeReexec(s: *Smoke, init: []const u8, eessi_version: []const u8) void {
    if (readable(s.a, init)) return;
    const via = s.get("SMOKE_EESSI_VIA") orelse "";
    if (std.mem.eql(u8, via, "host")) {
        s.err("EESSI init {s} is not readable.\n", .{init});
        s.fail(1);
    }
    const inside = s.get("SMOKE_INSIDE_APPTAINER") orelse "";
    const actions = s.get("GITHUB_ACTIONS") orelse "";
    if (inside.len > 0 or actions.len > 0) {
        s.err("EESSI init {s} is not readable.\n", .{init});
        s.fail(1);
    }
    const chosen = s.get("SMOKE_EESSI_VIA") orelse "apptainer";
    if (!std.mem.eql(u8, chosen, "apptainer")) {
        s.err("EESSI init {s} is not readable.\n", .{init});
        s.fail(1);
    }
    const apptainer = s.which("apptainer") orelse {
        s.err("EESSI init {s} is not readable, and apptainer is not installed.\n", .{init});
        s.fail(1);
    };
    const cwd = std.process.currentPathAlloc(s.io, s.a) catch s.fail(1);
    const home = containerHome(s.a, s.get("HOME"), cwd) catch {
        s.err("HOME must not contain a colon, a newline, or a carriage return.\n", .{});
        s.fail(1);
    };
    // The proxy check reads only the environment.
    // A rejected proxy value fails the run before the tool download.
    const proxy_value: ?[]const u8 = switch (hostCvmfsProxy(s.get("CVMFS_HTTP_PROXY"), s.get("http_proxy"), s.get("HTTP_PROXY"))) {
        .none => null,
        .rejected => {
            s.err("CVMFS_HTTP_PROXY, http_proxy, or HTTP_PROXY contains a newline, a carriage return, a single quote, a tab, a leading or trailing space, a repeated space, an asterisk, a question mark, an opening bracket, an echo flag as its first word, or an @fqrn@ or @org@ template.\n", .{});
            s.fail(1);
        },
        .ok => |value| value,
    };
    // The client image includes curl and has no xz, so tar cannot extract a .tar.xz archive there.
    // The host downloads and extracts the tools, and the re-exec reuses that bindir.
    ensureTools(s);
    s.say("no host mount; running the same program in the EESSI client image", .{});
    const inside_exe = s.path("integration-smoke");
    Io.Dir.copyFileAbsolute(s.self_exe, inside_exe, s.io, .{ .replace = true }) catch s.fail(1);
    s.chmod(inside_exe, 0o755);
    const run_dir = s.path("cvmfs-run");
    const lib_dir = s.path("cvmfs-lib");
    s.mkdirp(run_dir);
    s.mkdirp(lib_dir);
    // --cleanenv drops the host proxy, and CernVM-FS does not read http_proxy.
    const proxy: ?ProxyBind = if (proxy_value) |value| blk: {
        const conf = s.path("cvmfs-proxy.conf");
        const text = proxyConfText(s.a, value) catch s.fail(1);
        s.writeFile(conf, text);
        break :blk .{ .value = value, .conf = conf };
    } else null;
    const argv = reexecArgv(s.a, apptainer, s.work, run_dir, lib_dir, eessi_version, home, inside_exe, proxy) catch s.fail(1);
    const code = s.call(argv);
    std.process.exit(code);
}

pub const ProxyBind = struct {
    value: []const u8,
    conf: []const u8,
};

/// Apptainer splits --home on a colon into a source and a destination.
fn homePathRejected(home: []const u8) bool {
    if (!std.fs.path.isAbsolute(home)) return true;
    if (std.mem.indexOfAny(u8, home, ":\n\r") != null) return true;
    return false;
}

/// The container home is the host HOME.
/// An empty or unset HOME uses /tmp.
/// A relative HOME is resolved against the working directory.
/// A colon, a newline, or a carriage return is refused.
pub fn containerHome(a: Allocator, value: ?[]const u8, cwd: []const u8) (Allocator.Error || error{BadHome})![]const u8 {
    const raw = value orelse "";
    if (raw.len == 0) return "/tmp";
    if (std.mem.indexOfAny(u8, raw, ":\n\r") != null) return error.BadHome;
    const home = try workDir(a, cwd, raw);
    if (homePathRejected(home)) return error.BadHome;
    return home;
}

/// Returns the apptainer exec arguments for the re-exec in the EESSI client image.
/// The image installs the CernVM-FS configuration and the cvmfs2 binary, and it does not mount the repository.
/// The arguments pass --fusemount for software.eessi.io and bind /var/run/cvmfs and /var/lib/cvmfs.
/// A host proxy is bind-mounted into default.d, because --cleanenv drops it.
/// The container home is set with --home.
/// Apptainer 1.6 ignores --env HOME.
/// A colon in the path is a source and destination pair, so that path is refused.
/// A path that is not absolute, or that contains a newline or a carriage return, is refused.
pub fn reexecArgv(
    a: Allocator,
    apptainer: []const u8,
    work: []const u8,
    run_dir: []const u8,
    lib_dir: []const u8,
    eessi_version: []const u8,
    home: []const u8,
    inside_exe: []const u8,
    proxy: ?ProxyBind,
) (Allocator.Error || error{BadHome})![]const []const u8 {
    if (homePathRejected(home)) return error.BadHome;
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, apptainer);
    try list.append(a, "exec");
    try list.append(a, "--cleanenv");
    try list.append(a, "--fusemount");
    try list.append(a, eessi_fuse);
    try list.append(a, "--bind");
    try list.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ work, work }));
    try list.append(a, "--bind");
    try list.append(a, try std.fmt.allocPrint(a, "{s}:/var/run/cvmfs", .{run_dir}));
    try list.append(a, "--bind");
    try list.append(a, try std.fmt.allocPrint(a, "{s}:/var/lib/cvmfs", .{lib_dir}));
    if (proxy) |p| {
        try list.append(a, "--bind");
        try list.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ p.conf, cvmfs_proxy_dest }));
    }
    // Apptainer 1.6 ignores --env HOME, warns, and keeps the account home.
    try list.append(a, "--home");
    try list.append(a, home);
    try list.append(a, "--env");
    try list.append(a, "SMOKE_INSIDE_APPTAINER=1");
    try list.append(a, "--env");
    try list.append(a, "SMOKE_TOOLS_READY=1");
    try list.append(a, "--env");
    try list.append(a, try std.fmt.allocPrint(a, "SMOKE_WORK={s}", .{work}));
    try list.append(a, "--env");
    try list.append(a, try std.fmt.allocPrint(a, "SMOKE_EESSI_VERSION={s}", .{eessi_version}));
    try list.append(a, client_image);
    try list.append(a, inside_exe);
    return list.items;
}

// ---- finding module files ----

fn findModule(s: *Smoke, prefix: []const u8) ?[]const u8 {
    var d = Io.Dir.cwd().openDir(s.io, prefix, .{ .iterate = true }) catch return null;
    defer d.close(s.io);
    var it = d.iterate();
    while (it.next(s.io) catch null) |entry| {
        const child = s.format("{s}/{s}", .{ prefix, entry.name });
        if (entry.kind == .directory) {
            if (findModule(s, child)) |hit| return hit;
        } else if (std.mem.endsWith(u8, child, "/all/SmokeStamp/1.0.lua")) {
            return child;
        }
    }
    return null;
}

fn listTree(s: *Smoke, dir: []const u8, depth: u8, fd: i32, only_dirs: bool) void {
    var d = Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true }) catch return;
    defer d.close(s.io);
    var it = d.iterate();
    while (it.next(s.io) catch null) |entry| {
        const child = s.format("{s}/{s}", .{ dir, entry.name });
        if (only_dirs) {
            if (entry.kind == .directory) writeFd(fd, "{s}\n", .{child});
        } else {
            writeFd(fd, "{s}\n", .{child});
        }
        if (entry.kind == .directory and depth > 0) listTree(s, child, depth - 1, fd, only_dirs);
    }
}

fn collectBaseNames(s: *Smoke, dir: []const u8, names: *std.ArrayList([]const u8)) void {
    var d = Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true }) catch s.fail(1);
    defer d.close(s.io);
    var it = d.iterate();
    while (it.next(s.io) catch null) |entry| {
        if (entry.kind == .directory) {
            collectBaseNames(s, s.format("{s}/{s}", .{ dir, entry.name }), names);
        } else if (entry.kind == .file) {
            names.append(s.a, s.a.dupe(u8, entry.name) catch s.fail(1)) catch s.fail(1);
        }
    }
}

fn keptNames(s: *Smoke, dir: []const u8) []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    collectBaseNames(s, dir, &names);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(s.a, " ", names.items) catch s.fail(1);
}

fn nowSeconds() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

pub const Civil = struct { year: i64, month: u8, day: u8, hour: u8, min: u8, sec: u8 };

pub fn civilUtc(seconds: i64) Civil {
    var days = @divFloor(seconds, 86400);
    var rem = seconds - days * 86400;
    if (rem < 0) {
        rem += 86400;
        days -= 1;
    }
    // Howard Hinnant's civil_from_days.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    return .{
        .year = y,
        .month = @intCast(m),
        .day = @intCast(d),
        .hour = @intCast(@divFloor(rem, 3600)),
        .min = @intCast(@divFloor(@mod(rem, 3600), 60)),
        .sec = @intCast(@mod(rem, 60)),
    };
}

fn stampNow(s: *Smoke) []const u8 {
    const c = civilUtc(nowSeconds());
    return s.format("{:0>4}{:0>2}{:0>2}{:0>2}{:0>2}{:0>2}", .{ @as(u64, @intCast(c.year)), c.month, c.day, c.hour, c.min, c.sec });
}

fn dayAgo(s: *Smoke, days: u32) []const u8 {
    const ran = s.captureMust(&.{ "date", "-d", s.format("{d} days ago", .{days}), "+%Y%m%d" });
    return s.format("{s}_120000", .{chomp(ran.stdout)});
}

/// Io.Dir.copyFileAbsolute in Zig 0.17.1 aborts unless both paths are absolute.
pub fn workDir(a: Allocator, cwd: []const u8, dir: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return dir;
    return std.fs.path.resolveAlloc(a, &.{ cwd, dir });
}

fn absoluteWork(s: *Smoke, dir: []const u8) []const u8 {
    // An absolute SMOKE_WORK value aliases the environment map, which loadEessi refills.
    if (std.fs.path.isAbsolute(dir)) return s.a.dupe(u8, dir) catch s.fail(1);
    const cwd = std.process.currentPathAlloc(s.io, s.a) catch s.fail(1);
    return workDir(s.a, cwd, dir) catch s.fail(1);
}

fn makeWork(s: *Smoke) []const u8 {
    if (s.get("SMOKE_WORK")) |w| {
        if (w.len > 0) {
            s.mkdirp(w);
            return absoluteWork(s, w);
        }
    }
    const tmp = s.get("TMPDIR") orelse "/tmp";
    const base = if (tmp.len == 0) "/tmp" else tmp;
    var tries: u8 = 0;
    while (tries < 16) : (tries += 1) {
        var stamp: [6]u8 = undefined;
        const got = linux.getrandom(&stamp, stamp.len, 0);
        if (linux.errno(got) != .SUCCESS) s.fail(1);
        const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
        var tag: [6]u8 = undefined;
        for (&tag, stamp) |*t, b| t.* = alphabet[b % alphabet.len];
        const dir = s.format("{s}/integration-smoke.{s}", .{ base, &tag });
        const z = s.a.dupeSentinel(u8, dir, 0) catch s.fail(1);
        if (linux.errno(linux.mkdir(z.ptr, 0o700)) == .SUCCESS) return absoluteWork(s, dir);
    }
    s.fail(1);
}

fn run(s: *Smoke) void {
    const eessi_version = s.get("SMOKE_EESSI_VERSION") orelse default_eessi_version;
    const version = if (eessi_version.len == 0) default_eessi_version else eessi_version;
    s.set("EESSI_VERSION", version);
    s.work = makeWork(s);
    s.set("WORK", s.work);
    s.say("work directory: {s}", .{s.work});
    const init = s.format("/cvmfs/software.eessi.io/versions/{s}/init/lmod/bash", .{version});
    maybeReexec(s, init, version);

    const bindir = s.path("bin");
    const cache = s.path("cache");
    ensureTools(s);

    s.step(s.format("load EESSI {s}", .{version}));
    for ([_][]const u8{ "EASYBUILD_INSTALLPATH", "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_PREFIX", "EESSI_PROJECT_INSTALL", "EESSI_SITE_INSTALL", "EESSI_CVMFS_INSTALL" }) |name| s.unset(name);
    loadEessi(s, init, false);
    s.say("module subdir before the guard: {s}", .{s.get("EESSI_SOFTWARE_SUBDIR") orelse "unset"});

    s.step("eessi-arch-guard decides the target");
    const guard = s.capture(&.{ "eessi-arch-guard", "--shell" });
    s.writeFile(s.path("arch-guard.err"), guard.stderr);
    if (guard.code != 0) {
        s.err("eessi-arch-guard failed\n", .{});
        writeFd(2, "{s}", .{guard.stderr});
        s.fail(1);
    }
    const guard_text = chomp(guard.stdout);
    s.writeFile(s.path("arch-guard.shell"), s.format("{s}\n", .{guard_text}));
    applyGuard(s, guard_text);
    s.set("PATH", s.format("{s}:{s}", .{ bindir, s.get("PATH") orelse "" }));
    const cpu_live = s.get("EESSI_SOFTWARE_SUBDIR") orelse {
        s.err("eessi-arch-guard left EESSI_SOFTWARE_SUBDIR unset\n", .{});
        s.fail(1);
    };
    if (cpu_live.len == 0) {
        s.err("eessi-arch-guard left EESSI_SOFTWARE_SUBDIR unset\n", .{});
        s.fail(1);
    }
    // The second EESSI load refills the process map, and this path is still needed then.
    const cpu = s.a.dupe(u8, cpu_live) catch s.fail(1);
    const target = std.mem.replaceOwned(u8, s.a, cpu, "/", "-") catch s.fail(1);
    s.say("target {s} (cpu_target {s})", .{ target, cpu });
    s.writeFile(s.path("cpu-target.txt"), s.format("{s}\n", .{cpu}));

    s.step("prepare a one-file easyconfig");
    const prefix = s.path("prefix");
    const src = s.path("sources");
    const easyconfigs = s.path("easyconfigs");
    const scratch = s.path("scratch");
    const tmp = s.path("tmp");
    const build = s.path("build");
    const logs = s.path("logs");
    const state = s.path("staged-state");
    const kept = s.path("kept");
    const lists = s.path("lists");
    for ([_][]const u8{ prefix, scratch, tmp, build, logs, state, kept, lists, s.path("working") }) |d| s.mkdirp(d);
    writeSources(s, src, easyconfigs);
    s.set("EESSI_USER_INSTALL", prefix);
    s.set("WORKING_DIR", s.path("working"));
    s.set("EASYBUILD_SOURCEPATH", src);
    const eb_common = [_][]const u8{
        s.format("--sourcepath={s}", .{src}),
        s.format("--tmpdir={s}", .{tmp}),
        s.format("--tmp-logdir={s}/easybuild", .{logs}),
    };
    s.mkdirp(s.format("{s}/easybuild", .{logs}));

    s.step("eb-local builds SmokeStamp through EESSI-extend");
    const stamp_ec = s.format("{s}/s/smokestamp/SmokeStamp-1.0.eb", .{easyconfigs});
    s.must(&.{ "eb-local", "eb", "--", eb_common[0], eb_common[1], eb_common[2], stamp_ec });
    const mod_file = findModule(s, prefix) orelse {
        s.err("SmokeStamp was not installed under {s}\n", .{prefix});
        listTree(s, prefix, 6, 2, true);
        s.fail(1);
    };
    s.say("module {s}", .{mod_file});
    const needle = s.format("/{s}/", .{cpu});
    if (std.mem.indexOf(u8, mod_file, needle) != null) {
        s.say("install is on the target the arch guard chose", .{});
    } else {
        s.err("SmokeStamp landed at {s}, not under the target {s}\n", .{ mod_file, cpu });
        s.fail(1);
    }
    const modules = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(mod_file).?).?).?;
    const software = s.format("{s}/software", .{std.fs.path.dirname(modules).?});
    if (!isDir(s.io, software)) {
        s.err("software directory {s} is missing\n", .{software});
        s.fail(1);
    }
    s.say("software {s}", .{software});
    s.say("modules {s}", .{modules});

    s.step("eb-local records a failed build for eb-keep-logs");
    for ([_][]const u8{ "EASYBUILD_INSTALLPATH", "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_PREFIX" }) |name| s.unset(name);
    const fail_ec = s.format("{s}/s/smokefail/SmokeFail-1.0.eb", .{easyconfigs});
    const fail_status = s.call(&.{ "eb-local", "eb", "--", eb_common[0], eb_common[1], eb_common[2], fail_ec });
    if (fail_status == 0) {
        s.err("SmokeFail was supposed to fail\n", .{});
        s.fail(1);
    }
    s.say("SmokeFail exit {d}", .{fail_status});
    if (s.which("eb") == null) loadEessi(s, init, true);
    const eb = s.which("eb") orelse {
        s.err("eb: command not found\n", .{});
        s.fail(1);
    };
    s.say("{s}", .{eb});
    s.set("EASYBUILD_TMPDIR", tmp);
    s.must(&.{ "eb-keep-logs", "failed", s.format("{d}", .{fail_status}), "SmokeFail-1.0", kept, s.format("{s}/easybuild", .{logs}) });
    if (!isFile(s.io, s.format("{s}/SmokeFail-1.0.failed.ebout.log", .{kept}))) {
        s.err("eb-keep-logs did not keep the EasyBuild log in {s}\n", .{kept});
        listTree(s, kept, 0, 2, false);
        s.fail(1);
    }
    s.say("kept {s}", .{keptNames(s, kept)});

    s.step("eb-keep-logs prunes old runs");
    const rotate_root = s.path("rotate");
    s.mkdirp(rotate_root);
    const old = dayAgo(s, 10);
    const mid = dayAgo(s, 3);
    s.mkdirp(s.format("{s}/{s}", .{ rotate_root, old }));
    s.mkdirp(s.format("{s}/{s}", .{ rotate_root, mid }));
    s.writeFile(s.format("{s}/{s}/build.log", .{ rotate_root, old }), "old run\n");
    s.writeFile(s.format("{s}/{s}/build.log", .{ rotate_root, mid }), "middle run\n");
    s.unset("EB_PIPELINE_LOG_DIR");
    s.must(&.{ "eb-keep-logs", "rotate", rotate_root, "--compress-after", "1", "--delete-after", "7" });
    if (exists(s.io, s.format("{s}/{s}", .{ rotate_root, old }))) {
        s.err("run {s} was not deleted\n", .{old});
        s.fail(1);
    }
    if (!isFile(s.io, s.format("{s}/{s}/build.log.gz", .{ rotate_root, mid })) or isFile(s.io, s.format("{s}/{s}/build.log", .{ rotate_root, mid }))) {
        s.err("run {s} was not compressed\n", .{mid});
        listTree(s, rotate_root, 8, 2, false);
        s.fail(1);
    }
    s.say("pruned {s} and compressed {s}", .{ old, mid });

    s.step("eb-staged-rebuild stages and swaps the install");
    const probe_out = s.path("probe.json");
    const probe = s.capture(&.{ "eb-staged-rebuild", "probe", "--json", "--path", software, "--eb", eb });
    s.writeFile(probe_out, probe.stdout);
    writeFd(2, "{s}", .{probe.stderr});
    s.say("probe written to {s}", .{probe_out});
    const stamp = stampNow(s);
    const run_id = s.format("smoke-{s}", .{stamp});
    // EESSI-extend sets umask 077, the sticky bit and a read-only install for a user prefix.
    // eb-staged-rebuild runs eb itself, so a plain stage stays mode 0755 while the live tree is mode 1500.
    s.must(&.{ "eb-staged-rebuild", "run", "--software", software, "--modules", modules, "--state-root", state, "--eb", eb, "--backend", "installpath", "--run-id", run_id, "--lock-timeout", "120", "--module", "SmokeStamp/1.0", "--", stamp_ec, "--rebuild", "--umask=077", "--sticky-bit", "--read-only-installdir", eb_common[0], eb_common[1], eb_common[2] });
    s.must(&.{ "eb-staged-rebuild", "status", "--state-root", state, run_id });
    s.say("staged run {s} published", .{run_id});

    s.step("eb-stack plans the list and eb-pipeline check accepts the site");
    const site = s.format("{s}/site.toml", .{lists});
    writeSite(s, .{
        .site = site,
        .lists = lists,
        .target = target,
        .cpu = cpu,
        .prefix = prefix,
        .software = software,
        .modules = modules,
        .stack = s.which("eb-stack").?,
        .keep = s.which("eb-keep-logs").?,
        .staged = s.which("eb-staged-rebuild").?,
        .easyconfigs = easyconfigs,
        .scratch = scratch,
        .tmp = tmp,
        .build = build,
        .sources = src,
        .logs = logs,
        .state = state,
    });
    s.must(&.{ "eb-pipeline", "check", "--site", site, "--lists-dir", lists, "--probe-tools" });
    s.must(&.{ "eb-stack", "stack", "order", "--easyconfigs", easyconfigs, "--root", "SmokeStamp==1.0", "--out", s.path("build-order.txt"), "--easystack-out", s.path("smoke.yml") });
    s.say("order:", .{});
    writeFd(1, "{s}", .{s.readFile(s.path("build-order.txt"))});
    s.must(&.{ "eb-pipeline", "plan", "--site", site, "--list", s.format("{s}/smoke.list", .{lists}), "--target", target, "--build-type", "production", "--run-id", run_id, "--log-stamp", s.format("{s}_120000", .{stamp[0..8]}), "--out", s.path("plan.json") });
    const shard = shardArgv(s.a, s.readFile(s.path("plan.json"))) orelse {
        s.err("the plan has no shard command\n", .{});
        s.fail(1);
    };
    s.say("plan step: {s}", .{joinQuoted(s, shard)});
    const shard_status = s.call(shard);
    if (!shardAccepted(shard_status)) {
        s.err("stack shard exited {d}\n", .{shard_status});
        s.fail(shard_status);
    }
    s.say("stack shard exit {d}", .{shard_status});
    s.say("eb-pipeline check and the shard plan step finished", .{});

    s.step("eb-cvmfs against a stub cvmfs_server");
    const cvmfs_bin = s.format("{s}/eb-cvmfs", .{bindir});
    if (!executable(s.a, cvmfs_bin)) {
        s.err("the published eb-pipeline release does not ship eb-cvmfs\n", .{});
        s.err("unpacked tools:\n", .{});
        var found: std.ArrayList([]const u8) = .empty;
        walkExecutables(s, cache, &found);
        for (found.items) |p| s.err("{s}\n", .{p});
        s.fail(1);
    }
    const stub = s.path("cvmfs-stub");
    const calls = s.path("cvmfs-calls");
    s.mkdirp(stub);
    const server = s.format("{s}/cvmfs_server", .{stub});
    const sync = s.format("{s}/sync-cache", .{stub});
    Io.Dir.copyFileAbsolute(s.self_exe, server, s.io, .{ .replace = true }) catch s.fail(1);
    Io.Dir.copyFileAbsolute(s.self_exe, sync, s.io, .{ .replace = true }) catch s.fail(1);
    s.chmod(server, 0o755);
    s.chmod(sync, 0o755);
    s.writeFile(calls, "");
    const saved_path = s.get("PATH") orelse "";
    s.set("PATH", s.format("{s}:{s}", .{ stub, saved_path }));
    s.set("CALLS", calls);
    s.set("REPOSITORY", "repo.example");
    s.must(&.{ "eb-cvmfs", "repo.example", "--", sync, "--marker" });
    s.say("cvmfs calls:", .{});
    const got = s.readFile(calls);
    writeFd(1, "{s}", .{got});
    if (!std.mem.eql(u8, got, stub_trace)) {
        s.err("unexpected cvmfs_server calls:\n{s}", .{got});
        s.fail(1);
    }
    s.say("eb-cvmfs published the stub transaction", .{});

    s.step("done");
    s.say("integration smoke passed", .{});
    s.say("target {s}", .{target});
    writeFd(1, "{s}", .{s.readFile(s.format("{s}/versions.txt", .{cache}))});
}

pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const all = init.minimal.args.toSlice(a) catch return 1;
    var argv: std.ArrayList([]const u8) = .empty;
    for (all) |arg| argv.append(a, arg) catch return 1;
    var s: Smoke = .{
        .a = a,
        .io = init.io,
        .env = init.environ_map,
        .self_exe = std.process.executablePathAlloc(init.io, a) catch return 1,
    };
    const argv0 = if (argv.items.len > 0) std.fs.path.basename(argv.items[0]) else "";
    if (std.mem.eql(u8, argv0, "cvmfs_server")) return runStub(&s, argv.items, false);
    if (std.mem.eql(u8, argv0, "sync-cache")) return runStub(&s, argv.items, true);
    if (argv.items.len > 1 and std.mem.eql(u8, argv.items[1], "__env0")) return dumpEnv(&s);
    run(&s);
    return 0;
}

test "machine names" {
    try std.testing.expectEqualStrings("x86_64", machineOf("x86_64").?);
    try std.testing.expectEqualStrings("aarch64", machineOf("arm64").?);
    try std.testing.expect(machineOf("riscv64") == null);
}

noinline fn reuseStack() void {
    var junk: [512]u8 = @splat(0xff);
    std.mem.doNotOptimizeAway(&junk);
}

test "machine name outlives uname" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();
    var s: Smoke = .{
        .a = arena_state.allocator(),
        .io = std.testing.io,
        .env = &env,
        .self_exe = "",
    };
    const arch = machine(&s);
    reuseStack();
    var uts: linux.utsname = undefined;
    try std.testing.expect(linux.errno(linux.uname(&uts)) == .SUCCESS);
    try std.testing.expectEqualStrings(machineOf(std.mem.sliceTo(&uts.machine, 0)).?, arch);
}

test "relative work directory is resolved against the current directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("/srv/smoke/work", try workDir(a, "/srv/smoke", "work"));
    try std.testing.expectEqualStrings("/srv/smoke/work", try workDir(a, "/srv/smoke", "./work"));
    try std.testing.expectEqualStrings("/srv/work", try workDir(a, "/srv/smoke", "../work"));
    try std.testing.expectEqualStrings("/work", try workDir(a, "/", "work"));
    try std.testing.expectEqualStrings("/data/work", try workDir(a, "/srv/smoke", "/data/work"));
}

test "checksum entry" {
    try std.testing.expectEqualStrings("abc", checksumFor("abc  SmokeStamp\n", "SmokeStamp").?);
    try std.testing.expectEqualStrings("abc", checksumFor("abc *SmokeStamp\n", "SmokeStamp").?);
    try std.testing.expect(checksumFor("abc  other\n", "SmokeStamp") == null);
}

test "dotted version" {
    try std.testing.expectEqualStrings("3.6.4", dottedVersion("eb-staged-rebuild 3.6.4 (x)").?);
    try std.testing.expect(dottedVersion("eb-local") == null);
}

test "guard lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const e = guardLine(a, "export Q='it'\"'\"'s'");
    try std.testing.expectEqualStrings("Q", e.export_line.name);
    try std.testing.expectEqualStrings("it's", e.export_line.value);
    try std.testing.expectEqualStrings("GONE", guardLine(a, "unset GONE").unset_line);
    try std.testing.expect(guardLine(a, "") == .none);
    try std.testing.expectEqualStrings("hello", guardLine(a, "hello").other);
}

test "release asset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const doc =
        \\{"tag_name":"v1.0.0","assets":[
        \\{"name":"eb-local-1.0.0-x86_64-linux-musl","browser_download_url":"https://example.org/a"},
        \\{"name":"eb-local-1.0.0-x86_64-linux-musl.sha256","browser_download_url":"https://example.org/b"}]}
    ;
    const r = try pickRelease(a, "eb-local", "x86_64", doc, &why);
    try std.testing.expectEqualStrings("eb-local-1.0.0-x86_64-linux-musl", r.asset);
    try std.testing.expectEqualStrings("eb-local-1.0.0-x86_64-linux-musl.sha256", r.checksum);
}

test "stub calls" {
    try std.testing.expect(stubCall("list") == .list);
    try std.testing.expect(stubCall("transaction") == .transaction);
    try std.testing.expect(stubCall("publish") == .publish);
    try std.testing.expect(stubCall("abort") == .abort);
    try std.testing.expect(stubCall("sync") == .unknown);
    try std.testing.expect(stubCall("nope") == .unknown);
    try std.testing.expectEqualStrings("list\ntransaction repo.example\nsync --marker\npublish repo.example\n", stub_trace);
}

test "smoke steps stay in order" {
    try std.testing.expect(stepMayFollow(.download, .load_eessi));
    try std.testing.expect(stepMayFollow(.load_eessi, .guard));
    try std.testing.expect(stepMayFollow(.guard, .prepare));
    try std.testing.expect(stepMayFollow(.prepare, .stamp));
    try std.testing.expect(stepMayFollow(.stamp, .failed));
    try std.testing.expect(stepMayFollow(.failed, .rotate));
    try std.testing.expect(stepMayFollow(.rotate, .staged));
    try std.testing.expect(stepMayFollow(.staged, .plan));
    try std.testing.expect(stepMayFollow(.plan, .cvmfs));
    try std.testing.expect(stepMayFollow(.cvmfs, .done));
    try std.testing.expect(!stepMayFollow(.done, .download));
    try std.testing.expect(!stepMayFollow(.load_eessi, .download));
}

test "shard exit of 0 or 3 is accepted" {
    try std.testing.expect(shardAccepted(0));
    try std.testing.expect(shardAccepted(3));
    try std.testing.expect(!shardAccepted(1));
    try std.testing.expect(!shardAccepted(2));
    try std.testing.expect(!shardAccepted(4));
}

test "stamp payload stays shell text" {
    try std.testing.expect(std.mem.startsWith(u8, stamp_payload, "#!/bin/sh\n"));
    try std.testing.expect(std.mem.indexOf(u8, stamp_payload, "stackhands-smoke") != null);
}

test "utc civil time and stamp digits" {
    const c = civilUtc(0);
    try std.testing.expectEqual(@as(i64, 1970), c.year);
    try std.testing.expectEqual(@as(u8, 1), c.month);
    try std.testing.expectEqual(@as(u8, 1), c.day);
    try std.testing.expectEqual(@as(u8, 0), c.hour);
    const text = try std.fmt.allocPrint(std.testing.allocator, "{:0>4}{:0>2}{:0>2}{:0>2}{:0>2}{:0>2}", .{ @as(u64, @intCast(c.year)), c.month, c.day, c.hour, c.min, c.sec });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("19700101000000", text);
}

test "shell quote and shard argv" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const quoted = try shellQuote(a, "a b");
    try std.testing.expectEqualStrings("'a b'", quoted);
    const tick = try shellQuote(a, "it's");
    try std.testing.expectEqualStrings("'it'\"'\"'s'", tick);
    const plain = try shellQuote(a, "SmokeStamp/1.0");
    try std.testing.expectEqualStrings("SmokeStamp/1.0", plain);
    const plan =
        \\{"phases":[{"name":"shard","status":"planned","commands":[{"argv":["eb-stack","stack","shard","--list","smoke.list"]}]}]}
    ;
    const argv = shardArgv(a, plan).?;
    try std.testing.expectEqual(@as(usize, 5), argv.len);
    try std.testing.expectEqualStrings("eb-stack", argv[0]);
    try std.testing.expectEqualStrings("shard", argv[2]);
    try std.testing.expect(shardArgv(a, "{\"phases\":[]}") == null);
}

test "reexec fusemounts the published EESSI client image" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const argv = try reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", "/tmp/home", "/tmp/work/integration-smoke", null);
    const want = [_][]const u8{
        "/usr/bin/apptainer",
        "exec",
        "--cleanenv",
        "--fusemount",
        eessi_fuse,
        "/tmp/work:/tmp/work",
        "/tmp/work/cvmfs-run:/var/run/cvmfs",
        "/tmp/work/cvmfs-lib:/var/lib/cvmfs",
        "SMOKE_INSIDE_APPTAINER=1",
        "SMOKE_TOOLS_READY=1",
        "SMOKE_WORK=/tmp/work",
        "SMOKE_EESSI_VERSION=2026.06",
        "--home",
        "/tmp/home",
        client_image,
        "/tmp/work/integration-smoke",
    };
    for (want) |item| {
        var found = false;
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, item)) found = true;
        }
        try std.testing.expect(found);
    }
    const image_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, client_image)) break i;
    } else unreachable;
    const fuse_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, eessi_fuse)) break i;
    } else unreachable;
    try std.testing.expect(fuse_at < image_at);
    try std.testing.expectEqualStrings(client_image, argv[argv.len - 2]);
    try std.testing.expectEqualStrings("/tmp/work/integration-smoke", argv[argv.len - 1]);
    try std.testing.expectEqualStrings("docker://ghcr.io/eessi/client:rocky8", client_image);
    for (argv) |arg| {
        try std.testing.expect(std.mem.indexOf(u8, arg, cvmfs_proxy_dest) == null);
    }
}

test "reexec bind-mounts a host CernVM-FS proxy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect(hostCvmfsProxy(null, null, null) == .none);
    try std.testing.expect(hostCvmfsProxy("", "", null) == .none);
    const preferred = hostCvmfsProxy("DIRECT", "http://other:3128", null);
    try std.testing.expect(preferred == .ok);
    try std.testing.expectEqualStrings("DIRECT", preferred.ok);
    const from_lower = hostCvmfsProxy(null, "http://proxy.example:3128", "http://upper:3128");
    try std.testing.expect(from_lower == .ok);
    try std.testing.expectEqualStrings("http://proxy.example:3128", from_lower.ok);
    const from_upper = hostCvmfsProxy("", null, "http://upper.example:8080");
    try std.testing.expect(from_upper == .ok);
    try std.testing.expectEqualStrings("http://upper.example:8080", from_upper.ok);
    try std.testing.expect(hostCvmfsProxy("http://bad.example:3128\n", "http://ok:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://bad\rexample:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://proxy.example/o'brien:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, " http://proxy.example:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://proxy.example:3128 ", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://a:1;  http://b:2", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://a:1;\thttp://b:2", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "*", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "5?-cern.conf", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "50-cern.con[f]", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-n", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-e", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-E", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-ne", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-nE", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-eE", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-n http://x", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-e http://a\\b", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-eee", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "-nnn", null) == .rejected);
    const spaced = hostCvmfsProxy(null, "http://a:1; http://b:2", null);
    try std.testing.expect(spaced == .ok);
    try std.testing.expectEqualStrings("http://a:1; http://b:2", spaced.ok);
    const slash = hostCvmfsProxy(null, "http://proxy.example/a\\b", null);
    try std.testing.expect(slash == .ok);
    try std.testing.expectEqualStrings("http://proxy.example/a\\b", slash.ok);
    const closed = hostCvmfsProxy(null, "http://a]b", null);
    try std.testing.expect(closed == .ok);
    try std.testing.expectEqualStrings("http://a]b", closed.ok);
    const later = hostCvmfsProxy(null, "http://x -n", null);
    try std.testing.expect(later == .ok);
    try std.testing.expectEqualStrings("http://x -n", later.ok);
    const dash = hostCvmfsProxy(null, "-", null);
    try std.testing.expect(dash == .ok);
    try std.testing.expectEqualStrings("-", dash.ok);
    const dashdash = hostCvmfsProxy(null, "--", null);
    try std.testing.expect(dashdash == .ok);
    try std.testing.expectEqualStrings("--", dashdash.ok);
    const glued = hostCvmfsProxy(null, "-nhttp://x", null);
    try std.testing.expect(glued == .ok);
    try std.testing.expectEqualStrings("-nhttp://x", glued.ok);
    const dash_x = hostCvmfsProxy(null, "-x http://proxy.example:3128", null);
    try std.testing.expect(dash_x == .ok);
    try std.testing.expectEqualStrings("-x http://proxy.example:3128", dash_x.ok);
    const upper_n = hostCvmfsProxy(null, "-N", null);
    try std.testing.expect(upper_n == .ok);
    try std.testing.expectEqualStrings("-N", upper_n.ok);
    try std.testing.expect(hostCvmfsProxy(null, "http://x@fqrn@y", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://@org@:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://@org@:@fqrn@/x", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://user:p@org@proxy.example:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "http://user:p@fqrn@proxy.example:3128", null) == .rejected);
    try std.testing.expect(hostCvmfsProxy(null, "@org@@", null) == .rejected);
    const userinfo = hostCvmfsProxy(null, "http://user:pass@proxy.example:3128", null);
    try std.testing.expect(userinfo == .ok);
    try std.testing.expectEqualStrings("http://user:pass@proxy.example:3128", userinfo.ok);
    const unknown_template = hostCvmfsProxy(null, "http://x@foo@y", null);
    try std.testing.expect(unknown_template == .ok);
    try std.testing.expectEqualStrings("http://x@foo@y", unknown_template.ok);
    const doubled = hostCvmfsProxy(null, "@@org@@", null);
    try std.testing.expect(doubled == .ok);
    try std.testing.expectEqualStrings("@@org@@", doubled.ok);
    const doubled_tail = hostCvmfsProxy(null, "@@org@", null);
    try std.testing.expect(doubled_tail == .ok);
    try std.testing.expectEqualStrings("@@org@", doubled_tail.ok);
    const upper_template = hostCvmfsProxy(null, "http://x@FQRN@y", null);
    try std.testing.expect(upper_template == .ok);
    try std.testing.expectEqualStrings("http://x@FQRN@y", upper_template.ok);
    const dollar = hostCvmfsProxy(null, "http://user:p$ass@proxy.example:3128", null);
    try std.testing.expect(dollar == .ok);
    try std.testing.expectEqualStrings("http://user:p$ass@proxy.example:3128", dollar.ok);
    const quoted = hostCvmfsProxy(null, "http://proxy.example/\"quoted\":3128", null);
    try std.testing.expect(quoted == .ok);
    try std.testing.expectEqualStrings("http://proxy.example/\"quoted\":3128", quoted.ok);

    const argv = try reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", "/tmp/home", "/tmp/work/integration-smoke", .{
        .value = "http://proxy.example:3128",
        .conf = "/tmp/work/cvmfs-proxy.conf",
    });
    const bind = "/tmp/work/cvmfs-proxy.conf:" ++ cvmfs_proxy_dest;
    const image_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, client_image)) break i;
    } else unreachable;
    const bind_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, bind)) break i;
    } else unreachable;
    const fuse_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, eessi_fuse)) break i;
    } else unreachable;
    try std.testing.expect(bind_at < image_at);
    try std.testing.expect(fuse_at < image_at);
    try std.testing.expectEqualStrings(client_image, argv[argv.len - 2]);
    try std.testing.expectEqualStrings("/tmp/work/integration-smoke", argv[argv.len - 1]);
}

test "container home refuses a path that --home would split" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("/tmp", try containerHome(a, null, "/tmp/work"));
    try std.testing.expectEqualStrings("/tmp", try containerHome(a, "", "/tmp/work"));
    try std.testing.expectEqualStrings("/home/builder", try containerHome(a, "/home/builder", "/tmp/work"));
    try std.testing.expectEqualStrings("/tmp/work/home/builder", try containerHome(a, "home/builder", "/tmp/work"));
    try std.testing.expectEqualStrings("/tmp/work/b", try containerHome(a, "a/../b", "/tmp/work"));
    try std.testing.expectError(error.BadHome, containerHome(a, "/tmp/a:b", "/tmp/work"));
    try std.testing.expectError(error.BadHome, containerHome(a, "/tmp/a:b:/tmp/a:b", "/tmp/work"));
    try std.testing.expectError(error.BadHome, containerHome(a, "home", "/tmp/a:b"));
    try std.testing.expectError(error.BadHome, containerHome(a, "/tmp/a\nb", "/tmp/work"));
    try std.testing.expectError(error.BadHome, containerHome(a, "/tmp/a\rb", "/tmp/work"));

    const bad = [_][]const u8{ "", "relative", "/tmp/a:b", "/tmp/a\nb" };
    for (bad) |home| {
        try std.testing.expectError(error.BadHome, reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", home, "/tmp/work/integration-smoke", null));
    }
    const argv = try reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", "/tmp/home", "/tmp/work/integration-smoke", null);
    const home_at = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--home")) break i;
    } else unreachable;
    try std.testing.expectEqualStrings("/tmp/home", argv[home_at + 1]);
}

test "proxy assignment keeps shell metacharacters when sourced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const values = [_][]const u8{
        "http://user:p$ass@proxy.example:3128;DIRECT",
        "http://x$(echo PWNED)",
        "http://proxy.example/`id`:9",
        "http://proxy.example/a\\b",
        "http://proxy.example/\"quoted\":3128",
        "http://proxy.example:3128|http://other:1",
        "http://a:1; http://b:2",
        "DIRECT",
    };
    for (values, 0..) |value, i| {
        const text = try proxyConfText(a, value);
        const path = try std.fmt.allocPrint(a, "/tmp/eb-pipeline-proxy-{d}-{d}.conf", .{ linux.getpid(), i });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
        const script = try std.fmt.allocPrint(a, ". '{s}'; printf %s \"$CVMFS_HTTP_PROXY\"", .{path});
        const ran = try std.process.run(std.testing.allocator, std.testing.io, .{
            .argv = &.{ "sh", "-c", script },
        });
        defer std.testing.allocator.free(ran.stdout);
        defer std.testing.allocator.free(ran.stderr);
        try std.testing.expectEqual(@as(u8, 0), codeOf(ran.term));
        try std.testing.expectEqualStrings(value, ran.stdout);
    }
}

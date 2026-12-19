//! `eb-pipeline audit`: ask eb-stack for vulnerability rebuild lists
//! (100% parity port of `src/audit.rs`).

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");
const tools = @import("tools.zig");
const eessi = @import("eessi.zig");
const run_mod = @import("run.zig");
const watch_mod = @import("watch.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;
const Fail = plan_mod.Fail;
const Planner = plan_mod.Planner;

const PHASE = "audit";

pub const Args = struct {
    site: *const schema.Site,
    site_file: ?[]const u8,
    target: *const schema.Target,
    findings: ?[]const u8,
    cves: []const []const u8,
    strict: bool,
    out_dir: []const u8,
};

pub fn run(
    a: Allocator,
    args: Args,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !union(enum) { ok: u8, err: Fail } {
    const self_bin = (try eb.selfExePath(a)) orelse "eb-pipeline";
    const scope: resolve.Scope = .{
        .site = args.site,
        .site_file = args.site_file,
        .target = args.target,
        .build_type = null,
        .run_id = "audit",
        .log_stamp = "audit",
        .self_bin = self_bin,
    };
    const planner = Planner.init(scope, "<audit>");

    native_exec.mkdirAllNative(a, args.out_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ args.out_dir, detail })) };
    };

    if (try watch_mod.needEbStack(a, args.site, env_map, envp)) |f| {
        return .{ .err = f };
    }

    const work = try std.fs.path.join(a, &.{ args.out_dir, "work" });
    if (zc.fsx.statAt(zc.fsx.cwd, work, false)) |st| {
        if (st.isLink()) {
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "refusing to replace symlink work directory {s}", .{work})) };
        }
        eb.removeTree(a, work);
    } else |err| switch (err) {
        error.NotFound => {},
        else => return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot clear {s}: {s}", .{ work, try eb.formatOsError(a, err) })) },
    }
    native_exec.mkdirAllNative(a, work) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ work, detail })) };
    };

    const probed = switch (try probeTargetEnv(a, &planner, work, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    if (try watch_mod.checkDirs(a, &probed.probe)) |f| return .{ .err = f };

    const local_dir = try watch_mod.localModulesDir(a, &planner);
    const eessi_mods = try eessi.scan(a, probed.probe.modules_dirs);
    const local_mods = try eessi.scan(a, &.{local_dir});
    const universe = switch (try watch_mod.stage(a, work, &eessi_mods, &local_mods)) {
        .ok => |u| u,
        .err => |f| return .{ .err = f },
    };
    const easyconfigs = try easyconfigTrees(a, args.site, &probed.env, &universe);
    var strict_backports: usize = 0;
    var rebuild_src: ?[]u8 = null;
    var rebuild_dst: ?[]u8 = null;
    defer if (rebuild_src) |p| a.free(p);
    defer if (rebuild_dst) |p| a.free(p);

    if (args.findings) |findings| {
        const out = try std.fs.path.join(a, &.{ work, "rebuild-set" });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ "rebuild-set", "--findings", findings });
        try pushEasyconfigs(a, &argv, easyconfigs);
        try argv.appendSlice(a, &.{
            "--installed",
            universe.installed,
            "--installed-label",
            probed.probe.software_subdir,
            "--out-dir",
            out,
        });
        const log_path = try std.fs.path.join(a, &.{ work, "rebuild-set.log" });
        const summary = switch (try runEbStack(a, &planner, argv.items, log_path, env_map)) {
            .ok => |s| s,
            .err => |f| return .{ .err = f },
        };
        const json_path = try std.fs.path.join(a, &.{ out, "rebuild-set.json" });
        switch (try eb.readJsonOutput(a, json_path, "eb-stack rebuild-set")) {
            .ok => {},
            .err => |msg| return .{ .err = Fail.failed(msg) },
        }
        strict_backports += parseMetric(summary, "backport") orelse 0;
        rebuild_src = try std.fs.path.join(a, &.{ out, "rebuilds" });
        rebuild_dst = try std.fs.path.join(a, &.{ args.out_dir, "rebuilds" });
    }

    if (args.cves.len > 0) {
        const lock: []const u8 = blk: {
            if (args.site.sbomOn()) |sb| {
                if (sb.lock) |l| if (l.len > 0) break :blk l;
            }
            return .{ .err = Fail.usage("--cve needs sbom.lock in the site file so `eb-stack stack sbom` can read the lock") };
        };
        const backport = try std.fs.path.join(a, &.{ work, "backport.md" });
        const sbom = try std.fs.path.join(a, &.{ work, "stack.cdx.json" });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            "stack",
            "sbom",
            "--lock",
            lock,
            "--backport-list",
            backport,
            "--out",
            sbom,
        });
        for (args.cves) |cve| {
            try argv.appendSlice(a, &.{ "--cve", cve });
        }
        const log_path = try std.fs.path.join(a, &.{ work, "stack-sbom.log" });
        const summary = switch (try runEbStack(a, &planner, argv.items, log_path, env_map)) {
            .ok => |s| s,
            .err => |f| return .{ .err = f },
        };
        switch (try eb.readJsonOutput(a, sbom, "eb-stack stack sbom")) {
            .ok => {},
            .err => |msg| return .{ .err = Fail.failed(msg) },
        }
        strict_backports += parseMetric(summary, "backport") orelse 0;

        const reach_generation: []const u8 = blk: {
            if (args.site.site.stack_generation) |g| if (g.len > 0) break :blk g;
            break :blk probed.probe.version;
        };
        for (args.cves) |cve| {
            const tag = try sanitizeTag(a, cve);
            const out = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "component-reach-{s}", .{tag}) });
            var reach_argv: std.ArrayList([]const u8) = .empty;
            try reach_argv.appendSlice(a, &.{
                "component-reach",
                "--cve",
                cve,
                "--generation",
                reach_generation,
            });
            try pushEasyconfigs(a, &reach_argv, easyconfigs);
            try reach_argv.appendSlice(a, &.{
                "--installed",
                universe.installed,
                "--out-dir",
                out,
            });
            const reach_log = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "component-reach-{s}.log", .{tag}) });
            _ = switch (try runEbStack(a, &planner, reach_argv.items, reach_log, env_map)) {
                .ok => |s| s,
                .err => |f| return .{ .err = f },
            };
            const reach_json = try std.fs.path.join(a, &.{ out, "component-reach.json" });
            switch (try eb.readJsonOutput(a, reach_json, "eb-stack component-reach")) {
                .ok => {},
                .err => |msg| return .{ .err = Fail.failed(msg) },
            }
        }
    }

    if (args.strict and strict_backports > 0) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(
            a,
            "strict mode: eb-stack reported {d} backport item(s); see {s}",
            .{ strict_backports, work },
        )) };
    }

    if (rebuild_src) |src| {
        if (rebuild_dst) |dst| {
            if (try copyRebuilds(a, src, dst)) |f| return .{ .err = f };
        }
    }

    eb.logPrint("INFO [{s}] {s}: wrote audit artifacts under {s}", .{ PHASE, args.target.name, args.out_dir });
    return .{ .ok = eb.Exit.ok };
}

fn sanitizeTag(a: Allocator, cve: []const u8) Allocator.Error![]u8 {
    const out = try a.alloc(u8, cve.len);
    for (cve, 0..) |c, i| {
        out[i] = if (c == '/' or c == '\\' or c == ' ') '_' else c;
    }
    return out;
}

fn probeTargetEnv(
    a: Allocator,
    planner: *const Planner,
    work: []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: struct { probe: eessi.Probe, env: resolve.EnvMap }, err: Fail } {
    const self_bin = try eb.selfExeOrDefault(a);
    const inner = [_][]const u8{ self_bin, "exec", "env-dump", "-" };
    const cmd = switch (try planner.planRoleCmd(a, PHASE, &inner)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    const log_path = try std.fs.path.join(a, &.{ work, "probe.log" });
    const env = try planner.scope.env(a);
    const unset = try planner.scope.eessiUnsetEnv(a);
    const cap = switch (try run_mod.execCaptureStdout(a, &cmd, &env, unset, log_path, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    if (cap.code != 0 or cap.stdout.len == 0) {
        return .{ .err = .{
            .code = eb.Exit.tempfail,
            .msg = try std.fmt.allocPrint(
                a,
                "the module environment of target {s} did not load (exit {d}); its output is in {s}",
                .{ planner.scope.target.name, cap.code, log_path },
            ),
        } };
    }
    const env_kv = try eessi.parseEnv0(a, cap.stdout);
    const watch = planner.scope.site.watchOn();
    const repo_override: ?[]const u8 = if (watch) |w| w.repository else null;
    const dirs_override: []const []const u8 = if (watch) |w| w.modules_dirs else &.{};
    const pr = eessi.Probe.fromEnv(a, &env_kv, repo_override, dirs_override) catch |err| {
        return .{ .err = Fail.refused(try std.fmt.allocPrint(
            a,
            "no EESSI in the module environment of target {s}: {s}",
            .{ planner.scope.target.name, eessi.Probe.fromEnvErrorMessage(err) },
        )) };
    };
    return .{ .ok = .{ .probe = pr, .env = env_kv } };
}

fn easyconfigTrees(
    a: Allocator,
    site: *const schema.Site,
    env: *const resolve.EnvMap,
    u: *const watch_mod.Universe,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .{};

    if (site.watchOn()) |w| {
        const trees = try watch_mod.robotTrees(a, w, env);
        for (trees) |t| {
            if (!seen.contains(t)) {
                try seen.put(a, t, {});
                try out.append(a, t);
            }
        }
    }
    for ([_][]const u8{ u.eessi_dir, u.local_dir }) |d| {
        if (!seen.contains(d)) {
            try seen.put(a, d, {});
            try out.append(a, d);
        }
    }
    return out.toOwnedSlice(a);
}

fn pushEasyconfigs(a: Allocator, argv: *std.ArrayList([]const u8), trees: []const []const u8) Allocator.Error!void {
    for (trees) |t| {
        try argv.appendSlice(a, &.{ "--easyconfigs", t });
    }
}

fn runEbStack(
    a: Allocator,
    planner: *const Planner,
    tail: []const []const u8,
    log_path: []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: []u8, err: Fail } {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, tools.Tool.eb_stack.bin(planner.scope.site));
    try argv.appendSlice(a, tail);
    const cmd = switch (try planner.planRoleCmd(a, PHASE, argv.items)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    const env = try planner.scope.env(a);
    const unset = try planner.scope.eessiUnsetEnv(a);
    const code = switch (try run_mod.execLogged(a, &cmd, &env, unset, log_path, env_map)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    if (code != 0) {
        const exit_code: u8 = if (code == eb.Exit.usage)
            eb.Exit.usage
        else if (code == eb.Exit.sigint or code == eb.Exit.sigterm)
            @intCast(code)
        else
            eb.Exit.failed;
        const joined = try std.mem.join(a, " ", tail);
        return .{ .err = .{
            .code = exit_code,
            .msg = try std.fmt.allocPrint(a, "eb-stack {s} exited {d}; its output is in {s}", .{ joined, code, log_path }),
        } };
    }
    const text = eb.readTextFile(a, log_path, 64 * 1024 * 1024) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ log_path, detail })) };
    };
    return .{ .ok = text };
}

fn parseMetric(text: []const u8, key: []const u8) ?usize {
    var lines_rev: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| lines_rev.append(std.heap.page_allocator, l) catch break;
    defer lines_rev.deinit(std.heap.page_allocator);

    var idx = lines_rev.items.len;
    while (idx > 0) {
        idx -= 1;
        var words = std.mem.tokenizeAny(u8, lines_rev.items[idx], " \t\r");
        while (words.next()) |w| {
            if (std.mem.startsWith(u8, w, key) and w.len > key.len and w[key.len] == '=') {
                const val = w[key.len + 1 ..];
                if (std.fmt.parseInt(usize, val, 10)) |n| return n else |_| {}
            }
        }
    }
    return null;
}

fn ymlLeaf(name: []const u8) bool {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.endsWith(u8, name, ".yml");
}

fn containsName(items: []const []const u8, name: []const u8) bool {
    for (items) |it| if (std.mem.eql(u8, it, name)) return true;
    return false;
}

fn readNoFollowAt(a: Allocator, dir: zc.sys.fd_t, name: []const u8, max: usize) ![]u8 {
    const fd = try zc.sys.openat(dir, name, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0);
    defer zc.sys.close(fd);
    const st = try zc.fsx.fstat(fd);
    if (!st.isReg()) return error.NotARegularFile;
    if (st.size > @as(u64, @intCast(max))) return error.FileTooBig;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try zc.sys.read(fd, &buf);
        if (n == 0) break;
        if (out.items.len + n > max) return error.FileTooBig;
        try out.appendSlice(a, buf[0..n]);
    }
    if (st.size != 0 and @as(u64, @intCast(out.items.len)) != st.size) return error.Unexpected;
    return try out.toOwnedSlice(a);
}

fn writeNoFollowAt(a: Allocator, dir: zc.sys.fd_t, name: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(a, ".{s}.tmp", .{name});
    defer a.free(tmp);
    zc.sys.unlinkat(dir, tmp, 0) catch {};
    var created = false;
    defer if (created) zc.sys.unlinkat(dir, tmp, 0) catch {};
    const fd = try zc.sys.openat(dir, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o644);
    created = true;
    var live = true;
    errdefer if (live) zc.sys.close(fd);
    try zc.sys.writeAll(fd, bytes);
    try zc.sys.fsync(fd);
    live = false;
    zc.sys.close(fd);
    try zc.sys.renameat(dir, tmp, dir, name);
    created = false;
    zc.sys.fsync(dir) catch {};
}

fn assertDirFd(a: Allocator, path: []const u8, fd: zc.sys.fd_t) !?Fail {
    const st = zc.fsx.fstat(fd) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ path, detail }));
    };
    if (!st.isDir()) {
        return Fail.failed(try std.fmt.allocPrint(a, "rebuild directory {s} is not a directory", .{path}));
    }
    return null;
}

fn removeStaleYml(a: Allocator, dst: []const u8, dst_fd: zc.sys.fd_t, keep: []const []const u8) !?Fail {
    const dst_names = eb.listDirNames(a, dst) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dst, detail }));
    };
    for (dst_names) |name| {
        if (!ymlLeaf(name) or containsName(keep, name)) continue;
        zc.sys.unlinkat(dst_fd, name, 0) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot remove {s}/{s}: {s}", .{ dst, name, detail }));
        };
    }
    return null;
}

fn openDirNoFollow(path: []const u8) !zc.sys.fd_t {
    return zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0);
}

// Missing `src` is an empty rebuild set: drop stale dst `*.yml` and succeed.
fn copyRebuilds(a: Allocator, src: []const u8, dst: []const u8) !?Fail {
    var src_present = false;
    if (zc.fsx.statAt(zc.fsx.cwd, src, false)) |st| {
        if (st.isLink()) {
            return Fail.failed(try std.fmt.allocPrint(a, "refusing to follow symlink rebuild directory {s}", .{src}));
        }
        if (!st.isDir()) {
            return Fail.failed(try std.fmt.allocPrint(a, "rebuild directory {s} is not a directory", .{src}));
        }
        src_present = true;
    } else |err| switch (err) {
        error.NotFound => {},
        else => {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ src, detail }));
        },
    }

    var dst_present = false;
    if (zc.fsx.statAt(zc.fsx.cwd, dst, false)) |st| {
        if (st.isLink()) {
            return Fail.failed(try std.fmt.allocPrint(a, "refusing to follow symlink rebuild directory {s}", .{dst}));
        }
        if (!st.isDir()) {
            return Fail.failed(try std.fmt.allocPrint(a, "rebuild directory {s} is not a directory", .{dst}));
        }
        dst_present = true;
    } else |err| switch (err) {
        error.NotFound => {},
        else => {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ dst, detail }));
        },
    }

    if (!src_present and !dst_present) return null;
    if (!dst_present) {
        native_exec.mkdirAllNative(a, dst) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dst, detail }));
        };
    }

    const dst_fd = openDirNoFollow(dst) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ dst, detail }));
    };
    defer zc.sys.close(dst_fd);
    if (try assertDirFd(a, dst, dst_fd)) |f| return f;

    if (src_present) {
        const src_fd = openDirNoFollow(src) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ src, detail }));
        };
        defer zc.sys.close(src_fd);
        if (try assertDirFd(a, src, src_fd)) |f| return f;
        const names = eb.listDirNames(a, src) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ src, detail }));
        };
        var keep: std.ArrayList([]const u8) = .empty;
        defer keep.deinit(a);
        for (names) |name| if (ymlLeaf(name)) try keep.append(a, name);
        if (try removeStaleYml(a, dst, dst_fd, keep.items)) |f| return f;
        for (keep.items) |name| {
            const bytes = readNoFollowAt(a, src_fd, name, 64 * 1024 * 1024) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}/{s}: {s}", .{ src, name, detail }));
            };
            defer a.free(bytes);
            writeNoFollowAt(a, dst_fd, name, bytes) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return Fail.failed(try std.fmt.allocPrint(a, "cannot copy {s}/{s} to {s}/{s}: {s}", .{ src, name, dst, name, detail }));
            };
        }
        return null;
    }
    return removeStaleYml(a, dst, dst_fd, &.{});
}

test "parseMetric finds last backport= metric" {
    try std.testing.expectEqual(@as(?usize, 3), parseMetric("ok=1 backport=0\ncheck backport=3 done\n", "backport"));
    try std.testing.expectEqual(@as(?usize, null), parseMetric("no metrics here\n", "backport"));
}

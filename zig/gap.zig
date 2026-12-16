//! Opt-in site-layer gap and shadow reports delegated to `eb-stack`.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const tools = @import("tools.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const GapArgs = struct {
    gap_out: ?[]const u8 = null,
    generation: ?[]const u8 = null,
    shadow: bool = false,
};

fn pushUnique(a: Allocator, out: *std.ArrayList([]const u8), val: []const u8) !void {
    if (val.len == 0) return;
    for (out.items) |prev| {
        if (std.mem.eql(u8, prev, val)) return;
    }
    try out.append(a, try a.dupe(u8, val));
}

fn localModules(a: Allocator, site: *const schema.Site) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (site.targets) |*t| {
        const sc: resolve.Scope = .{
            .site = site,
            .site_file = null,
            .target = t,
            .build_type = null,
            .run_id = "",
            .log_stamp = "",
        };
        const mr = try sc.modulesRoot(a);
        const p = try std.fmt.allocPrint(a, "{s}/all", .{std.mem.trimEnd(u8, mr, "/")});
        try pushUnique(a, &out, p);
    }
    return try out.toOwnedSlice(a);
}

fn baseModules(a: Allocator, site: *const schema.Site, env_map: zc.env.Env) !struct {
    paths: []const []const u8,
    err: ?[]const u8,
} {
    var out: std.ArrayList([]const u8) = .empty;
    if (site.shards) |sh| {
        for (sh.installed_modules_dirs) |p| try pushUnique(a, &out, p);
        for (sh.installed_modules_dirs_from_env) |name| {
            const val = env_map.get(name) orelse {
                return .{ .paths = &.{}, .err = try std.fmt.allocPrint(a, "shards.installed_modules_dirs_from_env: {s} is unset", .{name}) };
            };
            var it = std.mem.splitScalar(u8, val, ':');
            while (it.next()) |seg| try pushUnique(a, &out, seg);
        }
    }
    if (site.watch) |w| {
        for (w.modules_dirs) |p| try pushUnique(a, &out, p);
    }
    if (out.items.len == 0) {
        return .{
            .paths = &.{},
            .err = "--gap-out needs a European Environment for Scientific Software Installations (EESSI) module tree in shards.installed_modules_dirs, shards.installed_modules_dirs_from_env, or watch.modules_dirs",
        };
    }
    return .{ .paths = try out.toOwnedSlice(a), .err = null };
}

fn easyconfigs(a: Allocator, site: *const schema.Site, env_map: zc.env.Env) !struct {
    paths: []const []const u8,
    err: ?[]const u8,
} {
    var out: std.ArrayList([]const u8) = .empty;
    if (site.shards) |sh| {
        for (sh.easyconfigs) |p| try pushUnique(a, &out, p);
        for (sh.easyconfigs_from_env) |name| {
            const val = env_map.get(name) orelse {
                return .{ .paths = &.{}, .err = try std.fmt.allocPrint(a, "shards.easyconfigs_from_env: {s} is unset", .{name}) };
            };
            var it = std.mem.splitScalar(u8, val, ':');
            while (it.next()) |seg| try pushUnique(a, &out, seg);
        }
    }
    if (site.watch) |w| {
        for (w.easyconfigs) |p| try pushUnique(a, &out, p);
    }
    if (out.items.len == 0) {
        return .{
            .paths = &.{},
            .err = "--gap-out needs a recipe tree in shards.easyconfigs or watch.easyconfigs",
        };
    }
    return .{ .paths = try out.toOwnedSlice(a), .err = null };
}

fn pushPairs(a: Allocator, argv: *std.ArrayList([]const u8), opt: []const u8, vals: []const []const u8) !void {
    for (vals) |v| {
        try argv.append(a, opt);
        try argv.append(a, v);
    }
}

pub const RunError = struct {
    code: u8,
    msg: []const u8,
};

fn joinArgs(a: Allocator, args: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (i > 0) try buf.append(a, ' ');
        try buf.appendSlice(a, arg);
    }
    return try buf.toOwnedSlice(a);
}

fn execSub(
    a: Allocator,
    bin: []const u8,
    sub_args: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !union(enum) { ok: zc.proc.Result, err: RunError } {
    const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} {s}`: No such file or directory (os error 2)", .{ bin, try joinArgs(a, sub_args) }),
        } };
    };
    var full: std.ArrayList([]const u8) = .empty;
    try full.append(a, bin);
    try full.appendSlice(a, sub_args);

    const out = zc.proc.run(a, resolved, full.items, envp, .{
        .stdout_limit = 32 * 1024 * 1024,
        .stderr_limit = 32 * 1024 * 1024,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |e| {
        const detail = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} {s}`: {s}", .{ bin, try joinArgs(a, sub_args), detail }),
        } };
    };
    return .{ .ok = out };
}

pub fn run(
    a: Allocator,
    site: *const schema.Site,
    args: GapArgs,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !?RunError {
    const out_dir = args.gap_out orelse return null;
    const generation = args.generation orelse {
        return .{ .code = eb.Exit.usage, .msg = "--gap-out requires --generation" };
    };

    native_exec.mkdirAllNative(a, out_dir) catch |e| {
        return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ out_dir, @errorName(e) }) };
    };

    const bm = try baseModules(a, site, env_map);
    if (bm.err) |e| return .{ .code = eb.Exit.usage, .msg = e };
    const ec = try easyconfigs(a, site, env_map);
    if (ec.err) |e| return .{ .code = eb.Exit.usage, .msg = e };

    const bin = tools.Tool.eb_stack.bin(site);

    var gap_args: std.ArrayList([]const u8) = .empty;
    try gap_args.appendSlice(a, &.{ "stack", "gap" });
    try pushPairs(a, &gap_args, "--site", try localModules(a, site));
    try pushPairs(a, &gap_args, "--installed", bm.paths);
    try pushPairs(a, &gap_args, "--easyconfigs", ec.paths);
    try gap_args.appendSlice(a, &.{ "--generation", generation, "--out-dir", out_dir });

    const gap_out = switch (try execSub(a, bin, gap_args.items, env_map, envp)) {
        .ok => |r| r,
        .err => |e| return e,
    };

    const gap_stdout = try std.fs.path.join(a, &.{ out_dir, "gap.stdout.log" });
    const gap_stderr = try std.fs.path.join(a, &.{ out_dir, "gap.stderr.log" });
    if (try eb.writeAtomic(a, gap_stdout, gap_out.stdout)) |e| {
        return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ gap_stdout, e }) };
    }
    if (try eb.writeAtomic(a, gap_stderr, gap_out.stderr)) |e| {
        return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ gap_stderr, e }) };
    }
    if (try eb.writeStdoutChecked(a, gap_out.stdout)) |e| {
        return .{ .code = eb.Exit.failed, .msg = e };
    }
    zc.sys.writeAll(2, gap_out.stderr) catch |e| {
        return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write stderr: {s}", .{@errorName(e)}) };
    };

    const gap_code: u8 = @intCast(@min(gap_out.term.code(), 255));
    if (gap_code != 0) {
        return .{
            .code = gap_code,
            .msg = try std.fmt.allocPrint(a, "`{s} {s}` exited {d}; its stderr is in {s}", .{ bin, try joinArgs(a, gap_args.items), gap_code, gap_stderr }),
        };
    }

    if (args.shadow) {
        var shadow_args: std.ArrayList([]const u8) = .empty;
        try shadow_args.appendSlice(a, &.{ "stack", "shadow" });
        try pushPairs(a, &shadow_args, "--easyconfigs", ec.paths);
        try pushPairs(a, &shadow_args, "--base", bm.paths);
        try shadow_args.append(a, "--json");

        const shadow_out = switch (try execSub(a, bin, shadow_args.items, env_map, envp)) {
            .ok => |r| r,
            .err => |e| return e,
        };

        const shadow_json = try std.fs.path.join(a, &.{ out_dir, "shadow.json" });
        const shadow_stderr = try std.fs.path.join(a, &.{ out_dir, "shadow.stderr.log" });
        if (try eb.writeAtomic(a, shadow_json, shadow_out.stdout)) |e| {
            return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ shadow_json, e }) };
        }
        if (try eb.writeAtomic(a, shadow_stderr, shadow_out.stderr)) |e| {
            return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ shadow_stderr, e }) };
        }
        zc.sys.writeAll(2, shadow_out.stderr) catch |e| {
            return .{ .code = eb.Exit.failed, .msg = try std.fmt.allocPrint(a, "cannot write stderr: {s}", .{@errorName(e)}) };
        };

        const shadow_code: u8 = @intCast(@min(shadow_out.term.code(), 255));
        if (shadow_code != 0) {
            return .{
                .code = shadow_code,
                .msg = try std.fmt.allocPrint(a, "`{s} {s}` exited {d}; its stderr is in {s}", .{ bin, try joinArgs(a, shadow_args.items), shadow_code, shadow_stderr }),
            };
        }
        switch (try eb.readJsonOutput(a, shadow_json, "eb-stack stack shadow")) {
            .ok => {},
            .err => |msg| {
                zc.sys.unlinkat(zc.fsx.cwd, shadow_json, 0) catch {};
                return .{ .code = eb.Exit.failed, .msg = msg };
            },
        }
    }

    return null;
}

//! Host checks for a `local` scheduler site (matches `src/host.rs`),
//! using `zig_common.proc` directly.
const std = @import("std");
const zc = @import("zig_common");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;

const ModuleTool = struct {
    name: []const u8,
    env_var: []const u8,
    prog: []const u8,
};

const module_tools = [_]ModuleTool{
    .{ .name = "Lmod", .env_var = "LMOD_CMD", .prog = "lmod" },
    .{ .name = "EnvironmentModules", .env_var = "MODULES_CMD", .prog = "modulecmd.tcl" },
    .{ .name = "EnvironmentModulesC", .env_var = "", .prog = "modulecmd" },
};

pub fn onPath(gpa: Allocator, env_map: zc.env.Env, prog: []const u8) bool {
    const path_env = env_map.get("PATH") orelse return false;
    const found = zc.proc.which(gpa, prog, path_env) catch return false;
    if (found) |p| {
        gpa.free(p);
        return true;
    }
    return false;
}

pub fn localProblems(gpa: Allocator, s: *const schema.Site, env_map: zc.env.Env) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |m| gpa.free(m);
        out.deinit(gpa);
    }
    const m = &s.modules;
    if (!std.mem.eql(u8, s.scheduler.kind, "local") or m.shell_init != null or m.init.len > 0) {
        return out.toOwnedSlice(gpa);
    }
    if (!onPath(gpa, env_map, "eb")) {
        try out.append(gpa, try gpa.dupe(
            u8,
            "`eb` is not on PATH, and the local scheduler runs it on this host; install EasyBuild (`pip install easybuild`) or load it through modules.init",
        ));
    }
    const set_val: ?[]const u8 = blk: {
        const v = env_map.get("EASYBUILD_MODULES_TOOL") orelse break :blk null;
        break :blk if (v.len > 0) v else null;
    };
    const name = set_val orelse "Lmod";
    for (module_tools) |mt| {
        if (!std.mem.eql(u8, mt.name, name)) continue;
        const by_var = mt.env_var.len > 0 and blk: {
            const v = env_map.get(mt.env_var) orelse break :blk false;
            break :blk v.len > 0;
        };
        if (!by_var and !onPath(gpa, env_map, mt.prog)) {
            const how = if (mt.env_var.len == 0)
                try std.fmt.allocPrint(gpa, "`{s}` on PATH", .{mt.prog})
            else
                try std.fmt.allocPrint(gpa, "{s} or `{s}` on PATH", .{ mt.env_var, mt.prog });
            defer gpa.free(how);
            const why = if (set_val != null)
                "EASYBUILD_MODULES_TOOL names"
            else
                "EASYBUILD_MODULES_TOOL is unset, so EasyBuild uses";
            try out.append(gpa, try std.fmt.allocPrint(
                gpa,
                "{s} {s} and this host has no {s}; set modules.shell_init to the module tool's init (EESSI's init/lmod/bash provides Lmod), or install one and set EASYBUILD_MODULES_TOOL",
                .{ why, mt.name, how },
            ));
        }
        break;
    }
    return out.toOwnedSlice(gpa);
}

pub fn ebHint(gpa: Allocator, first: []const u8) Allocator.Error![]u8 {
    const hint = if (std.mem.indexOf(u8, first, "No compatible 'python'") != null)
        "; set EB_PYTHON to the Python that has EasyBuild installed, or put its directory first on PATH"
    else
        "";
    return std.fmt.allocPrint(gpa, "`eb --version` fails on this host: {s}{s}", .{ first, hint });
}

pub fn ebProblem(gpa: Allocator, s: *const schema.Site, env_map: zc.env.Env, envp: zc.proc.Envp) Allocator.Error!?[]u8 {
    const m = &s.modules;
    if (!std.mem.eql(u8, s.scheduler.kind, "local") or m.shell_init != null or m.init.len > 0) {
        return null;
    }
    const path_env = env_map.get("PATH") orelse return null;
    const eb_exe = (try zc.proc.which(gpa, "eb", path_env)) orelse return null;
    defer gpa.free(eb_exe);

    const argv = [_][]const u8{ eb_exe, "--version" };
    const r = zc.proc.run(gpa, eb_exe, &argv, envp, .{
        .stdout_limit = 64 * 1024,
        .stderr_limit = 64 * 1024,
        .exec_error = true,
    }) catch |err| {
        return try ebHint(gpa, @errorName(err));
    };
    defer {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    if (r.term.code() == 0) return null;

    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(gpa);
    try combined.appendSlice(gpa, r.stdout);
    try combined.appendSlice(gpa, r.stderr);

    var first: []const u8 = "no output";
    var lines = std.mem.splitScalar(u8, combined.items, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) {
            first = trimmed;
            break;
        }
    }
    return try ebHint(gpa, first);
}

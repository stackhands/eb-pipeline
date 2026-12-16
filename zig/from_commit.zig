//! Opt-in `check --check-from-commit` delegation to `eb-stack stack from-commit`.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    easyconfigs_repo: ?[]const u8 = null,
    easyblocks_repo: ?[]const u8 = null,
    easybuild_version: ?[]const u8 = null,
};

pub fn hasYamlExt(path: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "yml") or std.ascii.eqlIgnoreCase(ext, "yaml");
}

pub fn ebStackBin(site: ?*const schema.Site) []const u8 {
    return if (site) |s| tools.Tool.eb_stack.bin(s) else tools.Tool.eb_stack.defaultBin();
}

pub fn buildArgv(a: Allocator, list_path: []const u8, opts: Options) ![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    try v.appendSlice(a, &.{ "stack", "from-commit", "--easystack", list_path, "--json" });
    if (opts.easyconfigs_repo) |r| try v.appendSlice(a, &.{ "--easyconfigs-repo", r });
    if (opts.easyblocks_repo) |r| try v.appendSlice(a, &.{ "--easyblocks-repo", r });
    if (opts.easybuild_version) |ver| try v.appendSlice(a, &.{ "--easybuild-version", ver });
    return try v.toOwnedSlice(a);
}

pub const RunOutcome = union(enum) {
    ok: u8,
    err: struct { code: u8, msg: []const u8 },
};

pub fn run(
    a: Allocator,
    site: ?*const schema.Site,
    list_path: []const u8,
    opts: Options,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !RunOutcome {
    if (!hasYamlExt(list_path)) {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "--check-from-commit needs an easystack .yml or .yaml path, not {s}", .{list_path}),
        } };
    }
    const bin = ebStackBin(site);
    const label = if (site) |s| s.site.name else "-";
    eb.logPrint("INFO [from-commit] {s}: running from-commit", .{label});

    const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} stack from-commit`: No such file or directory (os error 2)", .{bin}),
        } };
    };

    const args = try buildArgv(a, list_path, opts);
    var full: std.ArrayList([]const u8) = .empty;
    try full.append(a, bin);
    try full.appendSlice(a, args);

    const out = zc.proc.run(a, resolved, full.items, envp, .{
        .stdout_limit = 32 * 1024 * 1024,
        .stderr_limit = 32 * 1024 * 1024,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |e| {
        const detail = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} stack from-commit`: {s}", .{ bin, detail }),
        } };
    };

    if (out.stderr.len > 0) zc.sys.writeAll(2, out.stderr) catch {};
    const code: u8 = @intCast(@min(out.term.code(), 255));

    if (try eb.writeStdoutChecked(a, out.stdout)) |err_msg| {
        return .{ .err = .{ .code = eb.Exit.failed, .msg = err_msg } };
    }

    if (code == 0) {
        _ = std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{}) catch |e| {
            return .{ .err = .{
                .code = eb.Exit.failed,
                .msg = try std.fmt.allocPrint(a, "eb-stack stack from-commit wrote invalid JSON: {s}", .{@errorName(e)}),
            } };
        };
        eb.logPrint("INFO [from-commit] {s}: from-commit passed", .{label});
        return .{ .ok = 0 };
    } else {
        eb.logPrint("ERROR [from-commit] {s}: from-commit failed with status {d}", .{ label, code });
        return .{ .ok = code };
    }
}

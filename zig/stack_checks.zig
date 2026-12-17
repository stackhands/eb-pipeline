//! Opt-in delegation of build-list checks to `eb-stack`.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

pub const StackCheck = enum {
    files,
    arch,
    cuda_cc,
    generation,
    provided,
    known_failures,
    buildenv,

    pub fn fromStr(s: []const u8) ?StackCheck {
        if (std.mem.eql(u8, s, "files")) return .files;
        if (std.mem.eql(u8, s, "arch")) return .arch;
        if (std.mem.eql(u8, s, "cuda-cc")) return .cuda_cc;
        if (std.mem.eql(u8, s, "generation")) return .generation;
        if (std.mem.eql(u8, s, "provided")) return .provided;
        if (std.mem.eql(u8, s, "known-failures")) return .known_failures;
        if (std.mem.eql(u8, s, "buildenv")) return .buildenv;
        return null;
    }

    pub fn subcommand(self: StackCheck) []const u8 {
        return switch (self) {
            .files => "files",
            .arch => "arch",
            .cuda_cc => "cuda-cc",
            .generation => "generation",
            .provided => "provided",
            .known_failures => "known-failures",
            .buildenv => "buildenv",
        };
    }

    pub fn readsPlainList(self: StackCheck) bool {
        return self == .provided or self == .buildenv;
    }
};

fn pushUniquePairs(
    a: Allocator,
    argv: *std.ArrayList([]const u8),
    option: []const u8,
    values: []const []const u8,
) !void {
    var seen: std.ArrayList([]const u8) = .empty;
    for (values) |v| {
        var dup = false;
        for (seen.items) |prev| {
            if (std.mem.eql(u8, prev, v)) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            try seen.append(a, v);
            try argv.append(a, option);
            try argv.append(a, v);
        }
    }
}

fn easyconfigPaths(site: *const schema.Site) []const []const u8 {
    if (site.shards) |sh| return sh.easyconfigs;
    return &.{};
}

fn sourcePaths(a: Allocator, site: *const schema.Site, targets: []const *const schema.Target) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (targets) |t| {
        const sc: resolve.Scope = .{
            .site = site,
            .site_file = null,
            .target = t,
            .build_type = null,
            .run_id = "",
            .log_stamp = "",
        };
        const sp = try sc.sourcePaths(a);
        try out.appendSlice(a, sp);
    }
    return try out.toOwnedSlice(a);
}

fn hasYamlExt(path: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "yml") or std.ascii.eqlIgnoreCase(ext, "yaml");
}

pub fn validateListPath(a: Allocator, list_path: []const u8, checks: []const StackCheck) !?[]u8 {
    var plain: std.ArrayList([]const u8) = .empty;
    var has_easystack = false;
    for (checks) |c| {
        if (c.readsPlainList()) {
            var dup = false;
            for (plain.items) |p| {
                if (std.mem.eql(u8, p, c.subcommand())) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try plain.append(a, c.subcommand());
        } else {
            has_easystack = true;
        }
    }
    if (plain.items.len > 0 and has_easystack) {
        var joined: std.ArrayList(u8) = .empty;
        for (plain.items, 0..) |p, i| {
            if (i > 0) try joined.appendSlice(a, " and ");
            try joined.appendSlice(a, p);
        }
        return try std.fmt.allocPrint(
            a,
            "--stack-checks cannot combine {s} with easystack checks because they require different input formats",
            .{joined.items},
        );
    }
    if (plain.items.len > 0) return null;
    if (hasYamlExt(list_path)) return null;
    return try std.fmt.allocPrint(
        a,
        "--stack-checks needs an easystack .yml or .yaml path, not {s}",
        .{list_path},
    );
}

pub fn buildArgv(
    a: Allocator,
    site: *const schema.Site,
    list_path: []const u8,
    targets: []const *const schema.Target,
    check: StackCheck,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, "stack");
    try argv.append(a, check.subcommand());
    switch (check) {
        .files => {
            try argv.appendSlice(a, &.{ "--easystack", list_path });
            try pushUniquePairs(a, &argv, "--easyconfigs", easyconfigPaths(site));
            if (site.filesystems.configs_repo) |repo| {
                try argv.appendSlice(a, &.{ "--easyconfigs-repo", repo });
            }
            try pushUniquePairs(a, &argv, "--sourcepath", try sourcePaths(a, site, targets));
        },
        .arch => {
            var archs: std.ArrayList([]const u8) = .empty;
            for (targets) |t| if (t.cpu_target) |ct| try archs.append(a, ct);
            try pushUniquePairs(a, &argv, "--arch", archs.items);
            try argv.appendSlice(a, &.{ "--easystack", list_path });
            try pushUniquePairs(a, &argv, "--easyconfigs", easyconfigPaths(site));
        },
        .cuda_cc => {
            try argv.appendSlice(a, &.{ "--easystack", list_path });
            try pushUniquePairs(a, &argv, "--easyconfigs", easyconfigPaths(site));
        },
        .generation => {
            try argv.appendSlice(a, &.{ "--easystack", list_path });
        },
        .provided => {
            try argv.appendSlice(a, &.{ "--build-list", list_path });
            if (site.sbom) |sb| if (sb.lock) |lk| {
                try argv.appendSlice(a, &.{ "--baseline-lock", lk });
            };
            try argv.append(a, "--strict");
        },
        .known_failures => {
            var archs: std.ArrayList([]const u8) = .empty;
            for (targets) |t| if (t.cpu_target) |ct| try archs.append(a, ct);
            try pushUniquePairs(a, &argv, "--arch", archs.items);
            try argv.appendSlice(a, &.{ "--easystack", list_path });
            try pushUniquePairs(a, &argv, "--easyconfigs", easyconfigPaths(site));
            try argv.append(a, "--strict");
        },
        .buildenv => {
            try argv.appendSlice(a, &.{ "--build-list", list_path, "--strict" });
        },
    }
    return try argv.toOwnedSlice(a);
}

pub fn combinedCode(codes: []const u8) u8 {
    var best: u8 = 0;
    for (codes) |c| {
        if (c == 0) continue;
        if (best == 0) {
            best = c;
        } else if (c == 130 or c == 143) {
            best = c;
        } else if (best != 130 and best != 143) {
            if (c == 1) {
                best = 1;
            } else if (best != 1 and c > best) {
                best = c;
            }
        }
    }
    return if (best == 0) 1 else best;
}

pub const RunError = struct {
    code: u8,
    msg: []const u8,
};

pub fn run(
    a: Allocator,
    site: *const schema.Site,
    list_path: []const u8,
    target_name: ?[]const u8,
    checks: []const StackCheck,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !?RunError {
    if (try validateListPath(a, list_path, checks)) |err_msg| {
        return .{ .code = eb.Exit.usage, .msg = err_msg };
    }

    var targets: std.ArrayList(*const schema.Target) = .empty;
    if (target_name) |tn| {
        switch (try site.targetOrErr(a, tn)) {
            .ok => |t| try targets.append(a, t),
            .err => |msg| return .{ .code = eb.Exit.usage, .msg = msg },
        }
    } else {
        for (site.targets) |*t| try targets.append(a, t);
    }

    const bin = tools.Tool.eb_stack.bin(site);
    const label = target_name orelse "-";
    var failed: std.ArrayList([]const u8) = .empty;
    var codes: std.ArrayList(u8) = .empty;

    for (checks) |chk| {
        const name = chk.subcommand();
        eb.logPrint("INFO [stack-check] {s}: running {s}", .{ label, name });

        const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
            eb.logPrint("ERROR [stack-check] {s}: cannot start {s} for {s}: No such file or directory (os error 2)", .{ label, bin, name });
            try failed.append(a, name);
            try codes.append(a, eb.Exit.failed);
            continue;
        };

        const args = try buildArgv(a, site, list_path, targets.items, chk);
        var full: std.ArrayList([]const u8) = .empty;
        try full.append(a, bin);
        try full.appendSlice(a, args);

        const res = zc.proc.run(a, resolved, full.items, envp, .{
            .stdout_fd = 1,
            .stderr_fd = 2,
            .timeout_ms = null,
            .exec_error = true,
        }) catch |e| {
            const detail = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
            eb.logPrint("ERROR [stack-check] {s}: cannot start {s} for {s}: {s}", .{ label, bin, name, detail });
            try failed.append(a, name);
            try codes.append(a, eb.Exit.failed);
            continue;
        };

        const code: u8 = @intCast(@min(res.term.code(), 255));
        if (code == 0) {
            eb.logPrint("INFO [stack-check] {s}: {s} passed", .{ label, name });
        } else {
            eb.logPrint("ERROR [stack-check] {s}: {s} failed with status {d}", .{ label, name, code });
            try failed.append(a, name);
            try codes.append(a, code);
        }
    }

    if (failed.items.len == 0) return null;
    var joined: std.ArrayList(u8) = .empty;
    for (failed.items, 0..) |f, i| {
        if (i > 0) try joined.appendSlice(a, ", ");
        try joined.appendSlice(a, f);
    }
    return .{
        .code = combinedCode(codes.items),
        .msg = try std.fmt.allocPrint(a, "eb-stack checks failed: {s}", .{joined.items}),
    };
}

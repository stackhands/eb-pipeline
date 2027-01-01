//! Plan construction: phases, launch lines, environments, tool calls.
//!
//! The planner is pure. `run` executes the commands built here. Staged
//! rebuilds go through `exec rebuild`, cache finalisers through
//! `exec cache-finalize`, and built-in licence permissions through
//! `exec licence-apply`. No step is an embedded shell script.

const std = @import("std");
const licence = @import("licence.zig");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const easystack = @import("easystack");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const select_mod = @import("select.zig");
const tools = @import("tools.zig");
const eessi = @import("eessi.zig");
const package_plan = @import("package_plan.zig");

const Allocator = std.mem.Allocator;

pub const Fail = struct {
    code: u8,
    msg: []const u8,

    pub fn usage(msg: []const u8) Fail {
        return .{ .code = eb.Exit.usage, .msg = msg };
    }
    pub fn failed(msg: []const u8) Fail {
        return .{ .code = eb.Exit.failed, .msg = msg };
    }
    pub fn refused(msg: []const u8) Fail {
        return .{ .code = eb.Exit.refused, .msg = msg };
    }
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: Fail,
    };
}

pub const Cmd = struct {
    name: []const u8,
    argv: []const []const u8,
    env: resolve.EnvMap = .{},
    note: ?[]const u8 = null,
};

pub const PlanPhase = struct {
    name: []const u8,
    status: []const u8,
    reason: ?[]const u8 = null,
    role: ?[]const u8 = null,
    env: resolve.EnvMap = .{},
    commands: []const Cmd = &.{},
};

pub const Deselected = struct {
    easyconfig: []const u8,
    unit: []const u8,
};

/// Every phase, in the order a run goes through them.
pub const PHASES = [_][]const u8{
    "preflight",
    "licences",
    "shard",
    "sources",
    "admission",
    "build",
    "checks",
    "verification",
    "caches",
    "inventory",
    "logs",
};

/// The software tree of a staged rebuild whose trees come from the build
/// node, as the plan shows it; `exec rebuild --roots-from-env` puts the
/// node's tree in its place.
pub const NODE_SOFTWARE = "<EASYBUILD_INSTALLPATH>/software";

/// The module tree counterpart of `NODE_SOFTWARE`.
pub const NODE_MODULES = "<EASYBUILD_INSTALLPATH>/modules";

pub const Plan = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "plan",
    site: []const u8,
    target: []const u8,
    build_type: []const u8,
    run_id: []const u8,
    list: []const u8,
    package_plan_digest: ?[]const u8 = null,
    log_dir: []const u8,
    lines: usize,
    selected: ?usize = null,
    selected_list: ?[]const u8 = null,
    phases: []const PlanPhase,
    deselected: []const Deselected = &.{},
    input_attestation_json: ?[]const u8 = null,
};

pub const UnitKind = enum {
    all,
    cpu_prerequisites,
    prelude,
    shard,

    pub fn isPrelude(self: UnitKind) bool {
        return self == .cpu_prerequisites or self == .prelude;
    }
};

pub const Unit = struct {
    name: []const u8,
    kind: UnitKind,
    role: resolve.Role,
    lines: []const list_mod.ListLine,
    footprint: ?u64 = null,
    missing_footprints: u32 = 0,
    /// The lines `eb` runs, one for each of `lines`, when `stack shard
    /// --materialize` wrote the unit's `.local.list`. `lines` stays the
    /// line's identity, for logs, selection and resume.
    exec_lines: ?[]const list_mod.ListLine = null,
    waves: []const []const usize = &.{},

    /// An uncollapsed unit leaves `missing_footprints` at 0, so a null footprint is one default.
    pub fn admittedFootprint(self: *const Unit, default_footprint: ?u64) u64 {
        const d = default_footprint orelse 0;
        if (self.footprint == null and self.missing_footprints == 0) return d;
        return (self.footprint orelse 0) +| (d *| @as(u64, self.missing_footprints));
    }

    /// The line `eb` runs for `lines[i]`.
    pub fn execLine(self: *const Unit, i: usize) list_mod.ListLine {
        if (self.exec_lines) |e| return e[i];
        return self.lines[i];
    }
};

pub const BuildBatch = struct {
    index: usize,
    waves: []const []const usize,
    verified_waves: bool,

    pub fn lineIndices(self: *const BuildBatch, a: Allocator) ![]usize {
        var out: std.ArrayList(usize) = .empty;
        for (self.waves) |w| try out.appendSlice(a, w);
        return try out.toOwnedSlice(a);
    }
};

pub const BatchItem = struct {
    stem: []const u8,
    argv: []const []const u8,
    env: resolve.EnvMap,
    log_path: []const u8,
};

pub const BatchSpec = struct {
    concurrency: u32,
    waves: []const []const BatchItem,
};

const LineInner = struct {
    argv: []const []const u8,
    env: resolve.EnvMap,
    note: ?[]const u8,
};

pub const Planner = struct {
    scope: resolve.Scope,
    list_path: []const u8,
    job_id: ?[]const u8 = null,
    route_digest: ?[]const u8 = null,
    runtime_env: ?resolve.EnvMap = null,
    /// Whether `--force` gave a line `-f`: the run then builds a copy of
    /// the list, which `stack shard` reads.
    forced: bool = false,
    /// Whether `run` replaced easyblocks pins of the list with their files.
    pinned: bool = false,
    offline_bundle: ?[]const u8 = null,
    offline_wrapper: []const []const u8 = &.{},
    package_plan_input: ?package_plan.Input = null,
    verify_package_plan: bool = false,
    verify_elf: bool = false,
    elf_root: []const u8 = @import("elf_check.zig").default_root,

    pub fn init(scope: resolve.Scope, list_path: []const u8) Planner {
        return .{
            .scope = scope,
            .list_path = list_path,
        };
    }

    pub fn site(self: *const Planner) *const schema.Site {
        return self.scope.site;
    }

    pub fn selectLines(self: *const Planner, a: Allocator, lines: []const list_mod.ListLine) !Result(struct {
        kept: []const list_mod.ListLine,
        deselected: []const Deselected,
    }) {
        const sel = self.scope.target.select orelse {
            return .{ .ok = .{ .kept = lines, .deselected = &.{} } };
        };
        var kept: std.ArrayList(list_mod.ListLine) = .empty;
        var desel: std.ArrayList(Deselected) = .empty;
        for (lines) |l| {
            const sr = switch (try select_mod.selectLine(a, &sel, &l)) {
                .ok => |v| v,
                .err => |msg| return .{ .err = Fail.usage(msg) },
            };
            if (sr.planned) {
                const raw = if (sel.strip) blk: {
                    var buf: std.ArrayList(u8) = .empty;
                    switch (try list_mod.listWord(a, l.easyconfig)) {
                        .ok => |w0| try buf.appendSlice(a, w0),
                        .err => |msg| return .{ .err = Fail.usage(msg) },
                    }
                    for (sr.args) |arg| {
                        try buf.append(a, ' ');
                        switch (try list_mod.listWord(a, arg)) {
                            .ok => |wa| try buf.appendSlice(a, wa),
                            .err => |msg| return .{ .err = Fail.usage(msg) },
                        }
                    }
                    break :blk try buf.toOwnedSlice(a);
                } else l.raw;
                try kept.append(a, .{
                    .raw = raw,
                    .easyconfig = l.easyconfig,
                    .args = sr.args,
                });
            } else {
                try desel.append(a, .{
                    .easyconfig = l.easyconfig,
                    .unit = "all",
                });
            }
        }
        return .{ .ok = .{
            .kept = try kept.toOwnedSlice(a),
            .deselected = try desel.toOwnedSlice(a),
        } };
    }

    pub fn selectedListPath(self: *const Planner, a: Allocator) !?[]u8 {
        if (self.scope.target.select == null) return null;
        const ld = try self.scope.logDir(a);
        return try std.fmt.allocPrint(a, "{s}/selected-{s}.list", .{ ld, self.scope.target.name });
    }

    pub fn easystackListPath(self: *const Planner, a: Allocator) !?[]u8 {
        if (self.scope.target.select != null) return null;
        const st: []const u8 = if (self.package_plan_input != null)
            "package-plan"
        else if (easystack.isEasystack(self.list_path))
            "easystack"
        else if (self.forced)
            "forced"
        else if (self.pinned)
            "pinned"
        else
            return null;
        const ld = try self.scope.logDir(a);
        return try std.fmt.allocPrint(a, "{s}/{s}-{s}.list", .{ ld, st, self.scope.target.name });
    }

    fn shardList(self: *const Planner, a: Allocator) ![]const u8 {
        if (try self.selectedListPath(a)) |p| return p;
        if (try self.easystackListPath(a)) |p| return p;
        return self.list_path;
    }

    fn offlineInner(self: *const Planner, a: Allocator, phase: []const u8, inner: []const []const u8) ![]const []const u8 {
        if (self.offline_wrapper.len == 0) return inner;
        const apply = std.mem.eql(u8, phase, "admission") or
            std.mem.eql(u8, phase, "build") or
            std.mem.eql(u8, phase, "checks") or
            std.mem.eql(u8, phase, "caches") or
            std.mem.eql(u8, phase, "logs") or
            std.mem.eql(u8, phase, "licences");
        if (!apply) return inner;
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, self.offline_wrapper);
        try out.appendSlice(a, inner);
        return try out.toOwnedSlice(a);
    }

    fn wrappedRoutedWith(
        self: *const Planner,
        a: Allocator,
        role: resolve.Role,
        phase: []const u8,
        args: ?[]const u8,
        inner: []const []const u8,
        modules: bool,
        route_phase: ?[]const u8,
    ) !Result([]const []const u8) {
        const lr = try self.scope.launchRouted(a, role, phase, args, route_phase);
        const launch = switch (lr) {
            .ok => |v| v,
            .err => |m| return .{ .err = Fail.usage(m) },
        };
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, launch);
        if (modules) {
            try out.appendSlice(a, try self.scope.moduleWrap(a));
        }
        try out.appendSlice(a, try self.offlineInner(a, phase, inner));
        return .{ .ok = try out.toOwnedSlice(a) };
    }

    fn wrapped(
        self: *const Planner,
        a: Allocator,
        role: resolve.Role,
        phase: []const u8,
        inner: []const []const u8,
        modules: bool,
    ) !Result([]const []const u8) {
        return self.wrappedRoutedWith(a, role, phase, null, inner, modules, if (role == .cpu) phase else null);
    }

    pub fn shardDir(self: *const Planner, a: Allocator) ![]u8 {
        const base = if (self.site().filesystems.shard_dir) |sd|
            sd
        else
            try std.fmt.allocPrint(a, "{s}/shards", .{self.site().filesystems.scratch});
        if (self.scope.resume_preview) {
            return try std.fmt.allocPrint(a, "{s}/.resume-preview/{s}-resume-preview", .{ std.mem.trimEnd(u8, base, "/"), self.scope.run_id });
        }
        return try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), self.scope.run_id });
    }

    fn withEnvValues(self: *const Planner, a: Allocator, base: []const []const u8, names: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, base);
        for (names) |n| {
            if (self.runtime_env) |*vars| {
                const raw = vars.get(n) orelse "";
                var it = std.mem.splitScalar(u8, raw, ':');
                while (it.next()) |seg| {
                    if (seg.len > 0) try out.append(a, try a.dupe(u8, seg));
                }
            } else {
                try out.append(a, try std.fmt.allocPrint(a, "${{{s}}}", .{n}));
            }
        }
        return try out.toOwnedSlice(a);
    }

    fn installedModulesDirs(self: *const Planner, a: Allocator) ![]const []const u8 {
        const sh = self.site().shardsOn().?;
        return self.withEnvValues(a, sh.installed_modules_dirs, sh.installed_modules_dirs_from_env);
    }

    pub fn missingInstalledModulesDirs(self: *const Planner, a: Allocator) ![]const []const u8 {
        if (self.runtime_env == null) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (try self.installedModulesDirs(a)) |d| {
            if (zc.fsx.statAt(zc.fsx.cwd, d, true)) |_| {} else |err| {
                if (err == error.NotFound) try out.append(a, d);
            }
        }
        return try out.toOwnedSlice(a);
    }

    pub fn shardCmd(self: *const Planner, a: Allocator) !Result(Cmd) {
        const sh = self.site().shardsOn().?;
        // The trees and robot paths of the shard phase's own environment
        // are read there, by `exec shard-paths`, which appends them.
        var argv: std.ArrayList([]const u8) = .empty;
        if (sh.easyconfigs_url != null and sh.easyconfigs_repo != null) {
            const url = sh.easyconfigs_url.?;
            const repo = sh.easyconfigs_repo.?;
            try argv.appendSlice(a, &.{
                self.scope.self_bin,
                "exec",
                "commit-pins",
                try std.fmt.allocPrint(a, "--git={s}", .{sh.git orelse ""}),
                try std.fmt.allocPrint(a, "--repo={s}", .{repo}),
                try std.fmt.allocPrint(a, "--url={s}", .{url}),
            });
            for (sh.easyconfigs_fallback_urls) |f| {
                try argv.append(a, try std.fmt.allocPrint(a, "--fallback-url={s}", .{f}));
            }
            try argv.append(a, try std.fmt.allocPrint(a, "--branch={s}", .{sh.easyconfigs_branch}));
            try argv.append(a, try std.fmt.allocPrint(a, "--list={s}", .{try self.shardList(a)}));
            try argv.append(a, "--");
        }
        if (sh.planning_module_dirs.len > 0 or sh.planning_modulepath_match.len > 0 or sh.planning_robot_paths) {
            try argv.appendSlice(a, &.{ self.scope.self_bin, "exec", "shard-paths" });
            for (sh.planning_modulepath_match) |g| {
                try argv.append(a, try std.fmt.allocPrint(a, "--modulepath-match={s}", .{g}));
            }
            for (sh.planning_module_dirs) |d| {
                try argv.append(a, try std.fmt.allocPrint(a, "--module-dir={s}", .{d}));
            }
            if (sh.planning_robot_paths) {
                try argv.append(a, "--robot-paths");
                if (sh.easyconfigs_repo != null) try argv.append(a, "--build-robot-paths");
            }
            try argv.append(a, "--");
        }
        try argv.appendSlice(a, &.{
            tools.Tool.eb_stack.bin(self.site()),
            "stack",
            "shard",
            "--build-list",
            try self.shardList(a),
            "--shards",
            try std.fmt.allocPrint(a, "{d}", .{sh.count}),
            "--out-dir",
            try self.shardDir(a),
        });
        for (try self.withEnvValues(a, sh.easyconfigs, sh.easyconfigs_from_env)) |e| {
            try argv.appendSlice(a, &.{ "--easyconfigs", e });
        }
        if (sh.easyconfigs_repo) |repo| {
            try argv.appendSlice(a, &.{ "--easyconfigs-repo", repo, "--materialize" });
            for (try self.withEnvValues(a, &.{}, sh.build_robot_paths_from_env)) |p| {
                try argv.appendSlice(a, &.{ "--build-robot-path", p });
            }
        }
        const missing = try self.missingInstalledModulesDirs(a);
        for (try self.installedModulesDirs(a)) |d| {
            var is_missing = false;
            for (missing) |m| if (std.mem.eql(u8, m, d)) {
                is_missing = true;
                break;
            };
            if (!is_missing) try argv.appendSlice(a, &.{ "--installed-modules-dir", d });
        }
        if (sh.weights) |w| try argv.appendSlice(a, &.{ "--weights", w });
        if (sh.lift_cpu_prerequisites) try argv.append(a, "--lift-cpu-prerequisites");
        if (self.site().admissionOn()) |adm| {
            if (adm.quota_total) |q| {
                try argv.appendSlice(a, &.{ "--inode-quota", try std.fmt.allocPrint(a, "{d}", .{q}) });
                if (adm.margin) |m| {
                    try argv.appendSlice(a, &.{ "--inode-margin", try std.fmt.allocPrint(a, "{d}", .{m}) });
                }
            }
            if (adm.footprints) |f| try argv.appendSlice(a, &.{ "--inode-footprints", f });
            if (adm.line_overhead) |o| {
                try argv.appendSlice(a, &.{ "--inode-line-overhead", try std.fmt.allocPrint(a, "{d}", .{o}) });
            }
        }
        const w = switch (try self.wrapped(a, .plan, "shard", argv.items, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = "shard",
            .argv = w,
            .note = try std.fmt.allocPrint(a, "exit {d} means the plan was built unsharded and the list builds as one unit", .{sh.planner_exit_unsharded}),
        } };
    }

    pub fn orderCmd(self: *const Planner, a: Allocator, lines: []const list_mod.ListLine) !Result(Cmd) {
        const trees = resumeEasyconfigTrees(self.site());
        if (trees.len == 0) {
            return .{ .err = Fail.usage("[resume] needs easyconfigs, on resume.easyconfigs or shards.easyconfigs") };
        }
        const roots = try resumeRoots(a, lines);
        if (roots.len == 0) {
            return .{ .err = Fail.usage("[resume] found no package name to pass to stack order --root") };
        }
        const dir = try self.scope.logDir(a);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            tools.Tool.eb_stack.bin(self.site()),
            "stack",
            "order",
            "--out",
            try std.fs.path.join(a, &.{ dir, "input-order.txt" }),
            "--hashes-out",
            try std.fs.path.join(a, &.{ dir, "input-hashes.txt" }),
        });
        for (trees) |t| try argv.appendSlice(a, &.{ "--easyconfigs", t });
        for (roots) |r| try argv.appendSlice(a, &.{ "--root", r });
        const w = switch (try self.wrapped(a, .plan, "shard", argv.items, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = "order",
            .argv = w,
            .note = "input identity from stack order --hashes-out; a mismatch refuses --resume-result",
        } };
    }

    pub fn boundaryShardCmd(self: *const Planner, a: Allocator) !Result(Cmd) {
        const r = self.site().resumeOn().?;
        const trees = resumeEasyconfigTrees(self.site());
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            tools.Tool.eb_stack.bin(self.site()),
            "stack",
            "shard",
            "--build-list",
            try self.shardList(a),
            "--shards",
            try std.fmt.allocPrint(a, "{d}", .{r.shards}),
            "--out-dir",
            try self.shardDir(a),
        });
        for (trees) |t| try argv.appendSlice(a, &.{ "--easyconfigs", t });
        const w = switch (try self.wrapped(a, .plan, "shard", argv.items, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = "shard",
            .argv = w,
            .note = "restart boundaries; a successful unit whose outputs remain is skipped on --resume-result",
        } };
    }

    pub fn planRoleCmd(self: *const Planner, a: Allocator, phase: []const u8, inner: []const []const u8) !Result(Cmd) {
        const w = switch (try self.wrapped(a, .plan, phase, inner, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{ .name = phase, .argv = w } };
    }

    fn routePhase(role: resolve.Role, phase: []const u8) ?[]const u8 {
        return if (role == .cpu) phase else null;
    }

    fn routeEnv(self: *const Planner, a: Allocator, role: resolve.Role, phase: []const u8) !resolve.EnvMap {
        if (routePhase(role, phase)) |p| {
            return self.scope.routeEnv(a, p, self.route_digest);
        }
        return .{};
    }

    fn sourceExtraArgs(self: *const Planner) []const []const u8 {
        if (self.site().sourcesOn()) |so| return so.extra_args;
        return &.{};
    }

    fn robotOptions(self: *const Planner, a: Allocator, line: list_mod.ListLine) ![]const []const u8 {
        var filtered: std.ArrayList([]const u8) = .empty;
        for (line.args) |x| {
            if (!std.mem.startsWith(u8, x, "--rebuild")) try filtered.append(a, x);
        }
        var disable_robot = false;
        for (self.sourceExtraArgs()) |x| {
            if (std.mem.eql(u8, x, "--disable-robot")) {
                disable_robot = true;
                break;
            }
        }
        if (disable_robot) return withoutRobot(a, filtered.items);
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, "--robot");
        try out.appendSlice(a, filtered.items);
        return try out.toOwnedSlice(a);
    }

    const HookContext = struct {
        step: []const u8,
        requested: []const u8,
        mode_file: []const u8 = "",
        staged_run_id: []const u8 = "",
    };

    fn withHooksChain(self: *const Planner, a: Allocator, options: []const []const u8, env: *resolve.EnvMap, context: HookContext) ![]const []const u8 {
        const es = self.site().eessiOn() orelse return options;
        const chain = es.hooks_chain orelse return options;
        const ch = try chainHooks(a, options, chain);
        try env.put(a, "EB_PIPELINE_STEP", context.step);
        try env.put(a, "EB_PIPELINE_EASYCONFIG", context.requested);
        // The dispatcher decides on the compute node whether staging applies.
        try env.put(a, "EB_PIPELINE_REBUILD_MODE_FILE", context.mode_file);
        try env.put(a, "EB_PIPELINE_STAGED_RUN_ID", context.staged_run_id);
        if (ch.site) |sf| try env.put(a, "EB_SITE_HOOKS", sf);
        return ch.options;
    }

    fn sourceStep(
        self: *const Planner,
        a: Allocator,
        line: list_mod.ListLine,
        name: []const u8,
        unit_role: resolve.Role,
        recipes: []const []const u8,
        raw_options: []const []const u8,
    ) !Result(Cmd) {
        const alloc_arg = if (self.site().sourcesOn()) |so| so.alloc else null;
        var env = try self.scope.lineEnv(a, line.easyconfig);
        const options = try self.withHooksChain(a, raw_options, &env, .{
            .step = if (std.mem.startsWith(u8, name, "probe:")) "probe" else "fetch",
            .requested = line.easyconfig,
        });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "eb");
        var any_dash = false;
        for (recipes) |r| if (std.mem.startsWith(u8, r, "-")) {
            any_dash = true;
            break;
        };
        if (any_dash) {
            try argv.appendSlice(a, options);
            try argv.append(a, "--");
            try argv.appendSlice(a, recipes);
        } else {
            try argv.appendSlice(a, recipes);
            try argv.appendSlice(a, options);
        }
        const fe = try self.scope.fetchEnv(a);
        try env.extend(a, &fe);
        const he = try self.scope.hardwareEnv(a, unit_role);
        try env.extend(a, &he);
        const re = try self.routeEnv(a, unit_role, "sources");
        try env.extend(a, &re);

        const w = switch (try self.wrappedRoutedWith(a, .short, "sources", alloc_arg, argv.items, true, routePhase(unit_role, "sources"))) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{ .name = name, .argv = w, .env = env } };
    }

    pub fn prefetchCmd(self: *const Planner, a: Allocator, line: list_mod.ListLine, name: []const u8, unit_role: resolve.Role) !Result(Cmd) {
        if (try self.checkLine(a, line)) |f| return .{ .err = f };
        var opts: std.ArrayList([]const u8) = .empty;
        try opts.append(a, "--fetch");
        try opts.appendSlice(a, try self.robotOptions(a, line));
        try opts.appendSlice(a, self.sourceExtraArgs());
        return self.sourceStep(a, line, try std.fmt.allocPrint(a, "fetch:{s}", .{name}), unit_role, &.{line.easyconfig}, opts.items);
    }

    pub fn probeCmd(self: *const Planner, a: Allocator, line: list_mod.ListLine, name: []const u8, unit_role: resolve.Role) !Result(Cmd) {
        if (try self.checkLine(a, line)) |f| return .{ .err = f };
        var opts: std.ArrayList([]const u8) = .empty;
        try opts.appendSlice(a, try self.robotOptions(a, line));
        try opts.appendSlice(a, self.sourceExtraArgs());
        try opts.append(a, "--missing-modules");
        return self.sourceStep(a, line, try std.fmt.allocPrint(a, "probe:{s}", .{name}), unit_role, &.{line.easyconfig}, opts.items);
    }

    pub fn fetchMissingCmd(
        self: *const Planner,
        a: Allocator,
        line: list_mod.ListLine,
        name: []const u8,
        unit_role: resolve.Role,
        recipes: []const []const u8,
    ) !Result(Cmd) {
        if (try self.checkLine(a, line)) |f| return .{ .err = f };
        var filtered: std.ArrayList([]const u8) = .empty;
        for (line.args) |x| {
            if (!std.mem.startsWith(u8, x, "--rebuild") and !std.mem.eql(u8, x, "-r")) {
                try filtered.append(a, x);
            }
        }
        var opts: std.ArrayList([]const u8) = .empty;
        try opts.append(a, "--fetch");
        try opts.appendSlice(a, try withoutRobot(a, filtered.items));
        for (self.sourceExtraArgs()) |x| {
            if (!std.mem.eql(u8, x, "--disable-robot")) try opts.append(a, x);
        }
        return self.sourceStep(a, line, try std.fmt.allocPrint(a, "fetch:{s}", .{name}), unit_role, recipes, opts.items);
    }

    fn sourceEasyconfigs(self: *const Planner) []const []const u8 {
        const so = self.site().sourcesOn().?;
        if (so.easyconfigs.len > 0) return so.easyconfigs;
        if (self.site().shards) |sh| return sh.easyconfigs;
        return &.{};
    }

    pub fn offlinePlannerCmds(self: *const Planner, a: Allocator, lines: []const list_mod.ListLine) !Result([]const Cmd) {
        const bundle = self.offline_bundle orelse return .{ .ok = &.{} };
        const planner_dir = try std.fs.path.join(a, &.{ bundle, "planner" });
        const es_path = try std.fs.path.join(a, &.{ planner_dir, "easystack.yml" });
        const trees = self.sourceEasyconfigs();
        var commands: std.ArrayList(Cmd) = .empty;

        if (lines.len > 0) {
            var order: std.ArrayList([]const u8) = .empty;
            try order.appendSlice(a, &.{ tools.Tool.eb_stack.bin(self.site()), "stack", "order" });
            for (trees) |t| try order.appendSlice(a, &.{ "--easyconfigs", t });
            const roots = try resumeRoots(a, lines);
            std.mem.sort([]const u8, roots, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.lt);
            for (roots) |r| try order.appendSlice(a, &.{ "--root", r });
            try order.appendSlice(a, &.{
                "--out",
                try std.fs.path.join(a, &.{ planner_dir, "build-order.txt" }),
                "--easystack-out",
                es_path,
            });
            switch (try self.planRoleCmd(a, "offline-order", order.items)) {
                .ok => |c| try commands.append(a, c),
                .err => |f| return .{ .err = f },
            }

            var files: std.ArrayList([]const u8) = .empty;
            try files.appendSlice(a, &.{ tools.Tool.eb_stack.bin(self.site()), "stack", "files", "--easystack", es_path });
            for (trees) |t| try files.appendSlice(a, &.{ "--easyconfigs", t });
            for (try self.scope.sourcePaths(a)) |p| try files.appendSlice(a, &.{ "--sourcepath", p });
            switch (try self.planRoleCmd(a, "offline-files", files.items)) {
                .ok => |c| try commands.append(a, c),
                .err => |f| return .{ .err = f },
            }
        }

        const so = self.site().sourcesOn().?;
        for (so.foreign, 0..) |fgn, i| {
            const sub = try std.fmt.allocPrint(a, "foreign-{d:0>2}", .{i + 1});
            const inspect = [_][]const u8{
                tools.Tool.eb_stack.bin(self.site()),
                "package",
                "inspect",
                "--source",
                fgn.source,
                "--format",
                fgn.format,
                "--toolchain",
                fgn.toolchain,
                "--out-dir",
                try std.fs.path.join(a, &.{ planner_dir, sub }),
            };
            switch (try self.planRoleCmd(a, "offline-package-inspect", &inspect)) {
                .ok => |c| try commands.append(a, c),
                .err => |f| return .{ .err = f },
            }
        }
        return .{ .ok = try commands.toOwnedSlice(a) };
    }

    pub fn admissionCmd(self: *const Planner, a: Allocator, unit_name: []const u8, footprint: u64) !Result(Cmd) {
        const adm = self.site().admissionOn().?;
        const job = if (self.job_id) |j| j else try std.fmt.allocPrint(a, "${{{s}}}", .{adm.job_id_env});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            tools.Tool.eb_stack.bin(self.site()),
            "stack",
            "admit",
            "--reservations",
            adm.reservations orelse "",
            "--footprint",
            try std.fmt.allocPrint(a, "{d}", .{footprint}),
            "--job",
            job,
            "--lock-kind",
            adm.lock_kind,
        });
        if (adm.lock) |l| try argv.appendSlice(a, &.{ "--lock", l });
        if (adm.margin) |m| try argv.appendSlice(a, &.{ "--margin", try std.fmt.allocPrint(a, "{d}", .{m}) });
        if (adm.unknown_reserve) |u| try argv.appendSlice(a, &.{ "--unknown-reserve", try std.fmt.allocPrint(a, "{d}", .{u}) });
        if (adm.quota_gpfs) |fs| {
            try argv.appendSlice(a, &.{
                "--quota-gpfs",
                fs,
                "--quota-user",
                adm.quota_user orelse "",
                "--mmlsquota",
                adm.mmlsquota orelse "",
            });
        } else if (adm.quota_json) |j| {
            try argv.appendSlice(a, &.{ "--quota-json", j });
        }
        if (adm.live_jobs_user) |u| {
            try argv.appendSlice(a, &.{ "--live-jobs-user", u });
            for (adm.live_jobs_skip) |p| try argv.appendSlice(a, &.{ "--live-jobs-skip", p });
            try argv.appendSlice(a, &.{ "--squeue", self.site().scheduler.squeue orelse "" });
        }
        const w = switch (try self.wrapped(a, .short, "admission", argv.items, false)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "admit:{s}", .{unit_name}),
            .argv = w,
            .note = try std.fmt.allocPrint(a, "exit 78 retries up to {d} attempts, waiting {d}s doubling to at most {d}s", .{ adm.attempts, adm.wait_seconds, adm.max_wait_seconds }),
        } };
    }

    pub fn stagedEnabled(self: *const Planner) bool {
        const r = self.site().rebuildOn() orelse return false;
        return self.scope.target.staged orelse r.staged;
    }

    pub fn checkLine(self: *const Planner, a: Allocator, line: list_mod.ListLine) !?Fail {
        if (self.stagedEnabled() and wantsRebuild(line) and !(try installRoots(a, line.args)).validForSwap()) {
            return Fail.refused(try std.fmt.allocPrint(a, "{s}: staged installation roots require an absolute prefix or separate absolute software and module directories", .{line.easyconfig}));
        }
        const pol = self.site().list orelse return null;
        if (try lineRefusal(a, &pol, line)) |why| return Fail.refused(why);
        return null;
    }

    pub fn isStaged(self: *const Planner, a: Allocator, line: list_mod.ListLine) !bool {
        return self.stagedEnabled() and wantsRebuild(line) and (try eb.moduleRel(a, line.easyconfig)) != null;
    }

    /// Whether a staged rebuild takes its trees from the node that builds
    /// the line: with `modules.eessi.site_install`, `exec rebuild --roots-from-env`
    /// reads the install path there.
    pub fn stagedRootsFromNode(self: *const Planner) bool {
        const e = self.site().eessiOn() orelse return false;
        return e.site_install;
    }

    fn stagedSoftwareRoot(self: *const Planner, a: Allocator) ![]const u8 {
        if (self.stagedRootsFromNode()) return NODE_SOFTWARE;
        return try self.scope.softwareRoot(a);
    }

    fn stagedModulesRoot(self: *const Planner, a: Allocator) ![]const u8 {
        if (self.stagedRootsFromNode()) return NODE_MODULES;
        return try self.scope.modulesRoot(a);
    }

    fn lineModules(self: *const Planner, a: Allocator, line: list_mod.ListLine, staged: bool) ![]const u8 {
        if ((try installRoots(a, line.args)).modules) |modules| return modules;
        return if (staged) try self.stagedModulesRoot(a) else try self.scope.modulesRoot(a);
    }

    pub fn moduleBase(self: *const Planner, a: Allocator, line: list_mod.ListLine) !?[]u8 {
        const rel = (try eb.moduleRel(a, line.easyconfig)) orelse return null;
        const mr = try self.lineModules(a, line, true);
        return try std.fmt.allocPrint(a, "{s}/all/{s}", .{ mr, rel });
    }

    pub fn rebuildModeFile(self: *const Planner, a: Allocator, st: []const u8) ![]u8 {
        return try std.fmt.allocPrint(a, "{s}/{s}.rebuild-mode", .{ try self.scope.logDir(a), st });
    }

    /// `ebp-` and the first 16 hex digits of SHA-256(`<run-id>-<stem>`).
    /// The original `<run-id>-<stem>` is too long for EasyBuild's install lock
    /// file name under a deep tree; the command note still records it.
    pub fn stagedRunId(self: *const Planner, a: Allocator, st: []const u8) ![]u8 {
        const material = try std.fmt.allocPrint(a, "{s}-{s}", .{ self.scope.run_id, st });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(material, &digest, .{});
        const hex = "0123456789abcdef";
        var out = try a.alloc(u8, 4 + 16);
        @memcpy(out[0..4], "ebp-");
        for (digest[0..8], 0..) |b, i| {
            out[4 + i * 2] = hex[b >> 4];
            out[5 + i * 2] = hex[b & 0x0f];
        }
        return out;
    }

    pub fn inPlaceReason(self: *const Planner, a: Allocator, line: list_mod.ListLine) !?[]u8 {
        if (!self.stagedEnabled() or !wantsRebuild(line) or (try self.isStaged(a, line))) return null;
        return try std.fmt.allocPrint(
            a,
            "no module file {s}/all/<Name>/<version>[.lua] to look for; the rebuild runs as plain eb",
            .{try self.lineModules(a, line, true)},
        );
    }

    pub fn declaredOutputs(self: *const Planner, a: Allocator, line: list_mod.ListLine) ![][]const u8 {
        const rel = (try eb.moduleRel(a, line.easyconfig)) orelse return &.{};
        const root = std.mem.trimEnd(u8, try self.lineModules(a, line, false), "/");
        const base = try std.fmt.allocPrint(a, "{s}/all/{s}", .{ root, rel });
        const lua = try std.fmt.allocPrint(a, "{s}.lua", .{base});
        var out: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ lua, base }) |p| {
            if (zc.fsx.statAt(zc.fsx.cwd, p, true)) |st| {
                if (st.isReg()) try out.append(a, p);
            } else |_| {}
        }
        return try out.toOwnedSlice(a);
    }

    pub fn installed(self: *const Planner, a: Allocator, line: list_mod.ListLine) !bool {
        const rel = (try eb.moduleRel(a, line.easyconfig)) orelse return false;
        const base = try std.fmt.allocPrint(a, "{s}/all/{s}", .{ try self.lineModules(a, line, false), rel });
        const lua = try std.fmt.allocPrint(a, "{s}.lua", .{base});
        for ([_][]const u8{ lua, base }) |p| {
            if (zc.fsx.statAt(zc.fsx.cwd, p, true)) |st| {
                if (st.isReg()) return true;
            } else |_| {}
        }
        return false;
    }

    pub fn missingModule(self: *const Planner, a: Allocator, line: list_mod.ListLine) !?[]u8 {
        const required = if (self.site().list) |l| l.require_module else false;
        if (!required or (try self.installed(a, line))) return null;
        const rel = (try eb.moduleRel(a, line.easyconfig)) orelse "<Name>/<version>";
        return try std.fmt.allocPrint(
            a,
            "exited 0 and left no module file {s}/all/{s}[.lua], which list.require_module asks for",
            .{ try self.lineModules(a, line, false), rel },
        );
    }

    pub fn stateRootLock(self: *const Planner, a: Allocator, env_root: ?[]const u8) ![]u8 {
        const root = if (try self.scope.stateRoot(a)) |sr|
            sr
        else if (env_root) |er|
            (if (er.len > 0) er else blk: {
                const sw = try self.stagedSoftwareRoot(a);
                const parent = std.fs.path.dirname(sw) orelse "/";
                break :blk try std.fs.path.join(a, &.{ parent, ".eb-staged-rebuild" });
            })
        else blk: {
            const sw = try self.stagedSoftwareRoot(a);
            const parent = std.fs.path.dirname(sw) orelse "/";
            break :blk try std.fs.path.join(a, &.{ parent, ".eb-staged-rebuild" });
        };
        return try std.fs.path.join(a, &.{ root, ".lock" });
    }

    pub fn plainRebuildReason(self: *const Planner, a: Allocator, line: list_mod.ListLine) ![]u8 {
        const mb = (try self.moduleBase(a, line)) orelse "";
        return try std.fmt.allocPrint(
            a,
            "no module file {s}[.lua] on the node that built it; the rebuild ran as plain eb",
            .{mb},
        );
    }

    pub fn logStdout(self: *const Planner, a: Allocator, st: []const u8) ![]u8 {
        return try std.fmt.allocPrint(a, "{s}/{s}.stdout.log", .{ try self.scope.logDir(a), st });
    }

    pub fn tmpLogdir(self: *const Planner, a: Allocator, st: []const u8) ![]u8 {
        return try std.fmt.allocPrint(a, "{s}/easybuild-logs/{s}", .{ try self.scope.logDir(a), st });
    }

    pub fn batchLogStdout(self: *const Planner, a: Allocator, unit_name: []const u8, batch_index: usize) ![]u8 {
        return try std.fmt.allocPrint(a, "{s}/build-batch-{s}-{d}.stdout.log", .{ try self.scope.logDir(a), unit_name, batch_index });
    }

    pub fn batchDir(self: *const Planner, a: Allocator, unit_name: []const u8, batch_index: usize) ![]u8 {
        return try std.fmt.allocPrint(a, "{s}/build/batch-{s}-{d}", .{ try self.scope.logDir(a), unit_name, batch_index });
    }

    pub fn batchSpecPath(self: *const Planner, a: Allocator, unit_name: []const u8, batch_index: usize) ![]u8 {
        return try std.fs.path.join(a, &.{ try self.batchDir(a, unit_name, batch_index), "spec.json" });
    }

    pub fn batchReportPath(self: *const Planner, a: Allocator, unit_name: []const u8, batch_index: usize) ![]u8 {
        return try std.fs.path.join(a, &.{ try self.batchDir(a, unit_name, batch_index), "report.json" });
    }

    pub fn rotateLock(self: *const Planner, a: Allocator) !?[]u8 {
        const l = self.site().logsOn() orelse return null;
        if (l.rotate == null) return null;
        return try std.fs.path.join(a, &.{ self.site().filesystems.log_root, ".eb-pipeline-rotate.lock" });
    }

    pub fn keepLogsLock(self: *const Planner, a: Allocator) ![]u8 {
        return try std.fs.path.join(a, &.{ self.site().filesystems.log_root, ".eb-keep-logs-rotate.lock" });
    }

    pub fn anyStaged(self: *const Planner, a: Allocator, lines: []const list_mod.ListLine) !Result(bool) {
        const sel = switch (try self.selectLines(a, lines)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        for (sel.kept) |l| {
            if (try self.isStaged(a, l)) return .{ .ok = true };
        }
        return .{ .ok = false };
    }

    pub fn preludeBatching(self: *const Planner) schema.PreludeBatching {
        if (self.site().shards) |sh| return sh.prelude_batching;
        return .waves;
    }

    pub fn batchConcurrency(self: *const Planner, batch: *const BuildBatch) u32 {
        const configured: u32 = if (self.site().shards) |sh| @max(sh.prelude_concurrency, 1) else 1;
        return if (batch.verified_waves) configured else 1;
    }

    pub fn unitBatches(self: *const Planner, a: Allocator, unit: *const Unit, active_indices: []const usize) ![]const BuildBatch {
        const mode = self.preludeBatching();
        if (!unit.kind.isPrelude() or mode == .line or active_indices.len <= 1) {
            var out: std.ArrayList(BuildBatch) = .empty;
            for (active_indices, 0..) |li, idx| {
                const w = try a.alloc(usize, 1);
                w[0] = li;
                const ws = try a.alloc([]const usize, 1);
                ws[0] = w;
                try out.append(a, .{ .index = idx, .waves = ws, .verified_waves = false });
            }
            return try out.toOwnedSlice(a);
        }

        var waves_list: std.ArrayList([]const usize) = .empty;
        var verified = false;
        if (unit.waves.len > 0) {
            var seen = try a.alloc(bool, active_indices.len);
            defer a.free(seen);
            @memset(seen, false);
            for (unit.waves) |w| {
                var fw: std.ArrayList(usize) = .empty;
                for (w) |idx| {
                    for (active_indices, 0..) |ai, ai_i| if (ai == idx) {
                        if (seen[ai_i]) return error.IncompleteWaves;
                        seen[ai_i] = true;
                        try fw.append(a, idx);
                        break;
                    };
                }
                if (fw.items.len > 0) try waves_list.append(a, try fw.toOwnedSlice(a));
            }
            for (seen) |hit| if (!hit) return error.IncompleteWaves;
            if (waves_list.items.len == 0) return error.IncompleteWaves;
            verified = true;
        } else {
            try waves_list.append(a, try a.dupe(usize, active_indices));
        }

        const max_batch: usize = if (self.site().shards) |sh| @intCast(sh.prelude_max_batch) else 0;
        var out: std.ArrayList(BuildBatch) = .empty;

        switch (mode) {
            .unit => {
                if (max_batch == 0) {
                    try out.append(a, .{ .index = 0, .waves = try waves_list.toOwnedSlice(a), .verified_waves = verified });
                } else {
                    var cur: std.ArrayList([]const usize) = .empty;
                    var cur_count: usize = 0;
                    for (waves_list.items) |w| {
                        var rest = w;
                        while (rest.len > 0) {
                            if (cur_count == max_batch) {
                                try out.append(a, .{
                                    .index = out.items.len,
                                    .waves = try cur.toOwnedSlice(a),
                                    .verified_waves = verified,
                                });
                                cur = .empty;
                                cur_count = 0;
                            }
                            const take = @min(max_batch - cur_count, rest.len);
                            try cur.append(a, rest[0..take]);
                            cur_count += take;
                            rest = rest[take..];
                        }
                    }
                    if (cur.items.len > 0) {
                        try out.append(a, .{
                            .index = out.items.len,
                            .waves = try cur.toOwnedSlice(a),
                            .verified_waves = verified,
                        });
                    }
                }
            },
            .waves => {
                for (waves_list.items) |w| {
                    if (max_batch == 0 or w.len <= max_batch) {
                        const ws = try a.alloc([]const usize, 1);
                        ws[0] = w;
                        try out.append(a, .{ .index = out.items.len, .waves = ws, .verified_waves = verified });
                    } else {
                        var off: usize = 0;
                        while (off < w.len) {
                            const end = @min(off + max_batch, w.len);
                            const ws = try a.alloc([]const usize, 1);
                            ws[0] = w[off..end];
                            try out.append(a, .{ .index = out.items.len, .waves = ws, .verified_waves = verified });
                            off = end;
                        }
                    }
                }
            },
            .line => unreachable,
        }
        return try out.toOwnedSlice(a);
    }

    fn buildLineInner(self: *const Planner, a: Allocator, line: list_mod.ListLine, run: list_mod.ListLine, st: []const u8) !Result(LineInner) {
        if (try self.checkLine(a, line)) |f| return .{ .err = f };
        var staged: std.ArrayList([]const u8) = .empty;
        var staged_run_id: []const u8 = "";
        var note: ?[]const u8 = try self.inPlaceReason(a, line);

        const roots = try installRoots(a, line.args);
        if (try self.isStaged(a, line)) {
            const r = self.site().rebuildOn().?;
            const run_id = try self.stagedRunId(a, st);
            staged_run_id = run_id;
            try staged.appendSlice(a, &.{
                tools.Tool.eb_staged_rebuild.bin(self.site()),
                "run",
                "--software",
                roots.software orelse try self.stagedSoftwareRoot(a),
                "--modules",
                roots.modules orelse try self.stagedModulesRoot(a),
                "--backend",
                r.backend,
                "--run-id",
                run_id,
            });
            if (try self.scope.stateRoot(a)) |sr| try staged.appendSlice(a, &.{ "--state-root", sr });
            try staged.appendSlice(a, &.{ "--lock-timeout", try std.fmt.allocPrint(a, "{d}", .{r.lock_timeout}) });
            if (r.grace_hours) |g| try staged.appendSlice(a, &.{ "--grace-hours", try std.fmt.allocPrint(a, "{d}", .{g}) });
            if (r.prepare) |p| {
                try staged.appendSlice(a, &.{ "--prepare", p });
            } else if (self.site().licencesOn()) |lic| if (!lic.gids.isEmpty()) {
                try staged.appendSlice(a, &.{
                    "--prepare",
                    self.scope.self_bin,
                    "--prepare-arg=exec",
                    "--prepare-arg=staged-prepare",
                });
                const pkg = try eb.packageOf(a, line.easyconfig);
                if (try resolve.licenceGroup(a, lic, pkg.name, pkg.version)) |gname| {
                    if (lic.gids.get(gname)) |gid| {
                        try staged.append(a, try std.fmt.allocPrint(a, "--prepare-arg=--gid={d}", .{gid}));
                    }
                }
            };
            if (self.scope.ledgerConfig()) |c| try staged.appendSlice(a, &.{ "--ledger-config", c });
            try staged.append(a, "--");
            note = try std.fmt.allocPrint(
                a,
                "a staged rebuild when the build node has the module file, else plain eb; a staged rebuild's exit 2 is a refusal, 75 is pending; eb-staged-rebuild run id {s} is {s}-{s}",
                .{ run_id, self.scope.run_id, st },
            );
        }

        var options: std.ArrayList([]const u8) = .empty;
        try options.appendSlice(a, run.args);
        if (self.site().logsOn()) |l| if (l.keep_failed) {
            try options.append(a, try std.fmt.allocPrint(a, "--tmp-logdir={s}", .{try self.tmpLogdir(a, st)}));
        };

        var env = try self.scope.lineEnv(a, line.easyconfig);
        const mode_file = if (staged.items.len > 0) try self.rebuildModeFile(a, st) else "";
        const final_opts = try self.withHooksChain(a, options.items, &env, .{
            .step = "build",
            .requested = line.easyconfig,
            .mode_file = mode_file,
            .staged_run_id = staged_run_id,
        });
        const wrapper = self.site().buildWrapper(line.easyconfig);

        var plain: std.ArrayList([]const u8) = .empty;
        if (wrapper) |w| try plain.appendSlice(a, w);
        try plain.append(a, "eb");
        try pushEbLine(a, &plain, run.easyconfig, final_opts);

        if (staged.items.len > 0) {
            if (wrapper != null) {
                return .{ .err = Fail.usage(try std.fmt.allocPrint(
                    a,
                    "{s}: build_wrappers names a wrapper for a line that is a staged rebuild; eb-staged-rebuild runs eb itself, so drop the wrapper or the rebuild",
                    .{line.easyconfig},
                )) };
            }
            try pushEbLine(a, &staged, run.easyconfig, final_opts);
            const node = self.stagedRootsFromNode() and roots.modules == null;
            const module: []const u8 = if (node)
                (try eb.moduleRel(a, line.easyconfig)).?
            else
                (try self.moduleBase(a, line)).?;
            var inner: std.ArrayList([]const u8) = .empty;
            try inner.appendSlice(a, &.{
                self.scope.self_bin,
                "exec",
                "rebuild",
                "--module",
                module,
                "--mode-file",
                mode_file,
            });
            if (node) try inner.append(a, "--roots-from-env");
            try inner.appendSlice(a, &.{
                "--staged",
                try std.fmt.allocPrint(a, "{d}", .{staged.items.len}),
                "--",
            });
            try inner.appendSlice(a, staged.items);
            try inner.appendSlice(a, plain.items);
            return .{ .ok = .{ .argv = try inner.toOwnedSlice(a), .env = env, .note = note } };
        }
        return .{ .ok = .{ .argv = try plain.toOwnedSlice(a), .env = env, .note = note } };
    }

    pub fn buildCmd(self: *const Planner, a: Allocator, role: resolve.Role, line: list_mod.ListLine, run: list_mod.ListLine, st: []const u8) !Result(Cmd) {
        var inner = switch (try self.buildLineInner(a, line, run, st)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        const he = try self.scope.hardwareEnv(a, role);
        try inner.env.extend(a, &he);
        const re = try self.routeEnv(a, role, "build");
        try inner.env.extend(a, &re);
        const w = switch (try self.wrapped(a, role, "build", inner.argv, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "build:{s}", .{st}),
            .argv = w,
            .env = inner.env,
            .note = inner.note,
        } };
    }

    pub fn buildBatchSpec(
        self: *const Planner,
        a: Allocator,
        unit: *const Unit,
        batch: *const BuildBatch,
        stems: []const []const u8,
    ) !Result(BatchSpec) {
        const dir = try self.batchDir(a, unit.name, batch.index);
        var waves_out: std.ArrayList([]const BatchItem) = .empty;
        for (batch.waves) |w| {
            var items: std.ArrayList(BatchItem) = .empty;
            for (w) |li| {
                const inner = switch (try self.buildLineInner(a, unit.lines[li], unit.execLine(li), stems[li])) {
                    .ok => |v| v,
                    .err => |f| return .{ .err = f },
                };
                try items.append(a, .{
                    .stem = stems[li],
                    .argv = inner.argv,
                    .env = inner.env,
                    .log_path = try std.fmt.allocPrint(a, "{s}/{s}.stdout.log", .{ dir, stems[li] }),
                });
            }
            try waves_out.append(a, try items.toOwnedSlice(a));
        }
        return .{ .ok = .{
            .concurrency = self.batchConcurrency(batch),
            .waves = try waves_out.toOwnedSlice(a),
        } };
    }

    pub fn buildBatchCmd(
        self: *const Planner,
        a: Allocator,
        unit: *const Unit,
        batch: *const BuildBatch,
        stems: []const []const u8,
        runner_bin: []const u8,
    ) !Result(Cmd) {
        const spec = switch (try self.buildBatchSpec(a, unit, batch, stems)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        const unit_name = unit.name;
        const role = unit.role;
        var total_lines: usize = 0;
        for (spec.waves) |w| total_lines += w.len;
        const dir = try self.batchDir(a, unit_name, batch.index);
        const inner = [_][]const u8{
            runner_bin,
            "run-batch",
            "--spec",
            try std.fs.path.join(a, &.{ dir, "spec.json" }),
            "--report",
            try std.fs.path.join(a, &.{ dir, "report.json" }),
        };
        var env = try self.scope.hardwareEnv(a, role);
        const re = try self.routeEnv(a, role, "build");
        try env.extend(a, &re);
        const w = switch (try self.wrapped(a, role, "build", &inner, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "build-batch:{s}:{d}", .{ unit_name, batch.index }),
            .argv = w,
            .env = env,
            .note = try std.fmt.allocPrint(a, "grouped allocation for {s} batch {d}: {d} line(s) across {d} wave(s) (concurrency {d})", .{
                unit_name,
                batch.index,
                total_lines,
                spec.waves.len,
                spec.concurrency,
            }),
        } };
    }

    /// The allocation of a run that pulls its tasks: the node agent, which
    /// asks `eb-stack stack fill` what to build and reads the items of the
    /// batch's spec file.
    pub fn buildFillCmd(
        self: *const Planner,
        a: Allocator,
        unit: *const Unit,
        batch: *const BuildBatch,
        runner_bin: []const u8,
        plan_dir: []const u8,
        worker: []const u8,
    ) !Result(Cmd) {
        const role = unit.role;
        const dir = try self.batchDir(a, unit.name, batch.index);
        const inner = [_][]const u8{
            runner_bin,
            "run-fill",
            "--spec",
            try std.fs.path.join(a, &.{ dir, "spec.json" }),
            "--report",
            try std.fs.path.join(a, &.{ dir, "report.json" }),
            "--plan-dir",
            plan_dir,
            "--worker",
            worker,
            "--eb-stack",
            tools.Tool.eb_stack.bin(self.site()),
        };
        var env = try self.scope.hardwareEnv(a, role);
        const re = try self.routeEnv(a, role, "build");
        try env.extend(a, &re);
        const w = switch (try self.wrapped(a, role, "build", &inner, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        var total_lines: usize = 0;
        for (batch.waves) |wave| total_lines += wave.len;
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "build-fill:{s}", .{unit.name}),
            .argv = w,
            .env = env,
            .note = try std.fmt.allocPrint(a, "node agent {s} pulls up to {d} line(s) from {s}", .{ worker, total_lines, plan_dir }),
        } };
    }

    pub fn keepFailedCmd(self: *const Planner, a: Allocator, st: []const u8, status: []const u8) !Result(Cmd) {
        const inner = [_][]const u8{
            tools.Tool.eb_keep_logs.bin(self.site()),
            "failed",
            status,
            st,
            try self.scope.logDir(a),
            try self.tmpLogdir(a, st),
        };
        var env: resolve.EnvMap = .{};
        try env.put(a, "EASYBUILD_OUTPUT_STYLE", "basic");
        const w = switch (try self.wrapped(a, .short, "logs", &inner, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "keep-failed:{s}", .{st}),
            .argv = w,
            .env = env,
            .note = "runs after a failed line",
        } };
    }

    pub fn isLicensed(self: *const Planner, a: Allocator, line: list_mod.ListLine) !bool {
        const l = self.site().licencesOn() orelse return false;
        const pkg = try eb.packageOf(a, line.easyconfig);
        if (l.groups.get(pkg.name) != null) return true;
        if (l.required) |req| {
            for (req.software) |sw| if (std.mem.eql(u8, sw, pkg.name)) return true;
        }
        return false;
    }

    pub fn licenceApplyCmd(
        self: *const Planner,
        a: Allocator,
        line: list_mod.ListLine,
        run: list_mod.ListLine,
        st: []const u8,
        status: []const u8,
        code: []const u8,
    ) !Result(?Cmd) {
        const l = self.site().licencesOn() orelse return .{ .ok = null };
        if (!try self.isLicensed(a, line)) return .{ .ok = null };
        const inner: []const []const u8 = blk: {
            if (l.apply) |cmd_str| {
                switch (try list_mod.splitArgs(a, cmd_str)) {
                    .ok => |v| break :blk v,
                    .err => |msg| return .{ .err = Fail.usage(msg) },
                }
            }
            if (l.gids.isEmpty()) return .{ .ok = null };
            break :blk try self.licenceStep(a, l, line, run, st, status);
        };

        var env = try self.scope.lineEnv(a, line.easyconfig);
        try env.put(a, "EB_PIPELINE_LINE_STATUS", status);
        try env.put(a, "EB_PIPELINE_LINE_EXIT", code);
        try env.put(a, "EB_PIPELINE_EASYCONFIG", line.easyconfig);
        var opts_joined: std.ArrayList(u8) = .empty;
        for (line.args, 0..) |arg, i| {
            if (i > 0) try opts_joined.append(a, ' ');
            try opts_joined.appendSlice(a, arg);
        }
        try env.put(a, "EB_PIPELINE_LINE_OPTIONS", try opts_joined.toOwnedSlice(a));

        const w = switch (try self.wrapped(a, .short, "licences", inner, true)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        return .{ .ok = .{
            .name = try std.fmt.allocPrint(a, "licence-apply:{s}", .{st}),
            .argv = w,
            .env = env,
            .note = "runs after every build of a licensed line",
        } };
    }

    /// `eb-pipeline exec licence-apply` for `line`, which `eb` ran as `run`.
    fn licenceStep(
        self: *const Planner,
        a: Allocator,
        l: *const schema.Licences,
        line: list_mod.ListLine,
        run: list_mod.ListLine,
        st: []const u8,
        status: []const u8,
    ) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            self.scope.self_bin,
            "exec",
            "licence-apply",
            try std.fmt.allocPrint(a, "--easyconfig={s}", .{line.easyconfig}),
        });
        if (std.mem.startsWith(u8, run.easyconfig, "/")) {
            try argv.append(a, try std.fmt.allocPrint(a, "--recipe={s}", .{run.easyconfig}));
        } else {
            try argv.append(a, "--robot-paths-from-eb");
        }
        try argv.append(a, try std.fmt.allocPrint(a, "--status={s}", .{status}));
        for (run.args) |o| try argv.append(a, try std.fmt.allocPrint(a, "--line-option={s}", .{o}));
        try argv.append(a, try std.fmt.allocPrint(a, "--log-dir={s}", .{try self.scope.logDir(a)}));
        try argv.append(a, try std.fmt.allocPrint(a, "--stem={s}", .{st}));

        var licensed: std.ArrayList([]const u8) = .empty;
        for (l.groups.entries) |e| try licensed.append(a, e.key);
        if (l.required) |req| for (req.software) |n| try licensed.append(a, n);
        sortStrs(licensed.items);
        var prev: ?[]const u8 = null;
        for (licensed.items) |n| {
            if (prev) |p| if (std.mem.eql(u8, p, n)) continue;
            prev = n;
            try argv.append(a, try std.fmt.allocPrint(a, "--licensed={s}", .{n}));
        }

        var group_keys: std.ArrayList([]const u8) = .empty;
        for (l.groups.entries) |e| try group_keys.append(a, e.key);
        sortStrs(group_keys.items);
        for (group_keys.items) |n| {
            const g = l.groups.get(n).?;
            const gid = l.gids.get(g) orelse 0;
            try argv.append(a, try std.fmt.allocPrint(a, "--group={s}={s}:{d}", .{ n, g, gid }));
        }

        var below_keys: std.ArrayList([]const u8) = .empty;
        for (l.below_version.entries) |e| try below_keys.append(a, e.key);
        sortStrs(below_keys.items);
        for (below_keys.items) |n| {
            const v = l.below_version.get(n).?;
            try argv.append(a, try std.fmt.allocPrint(a, "--below={s}={s}", .{ n, v }));
        }
        return try argv.toOwnedSlice(a);
    }

    pub fn rotateCmd(self: *const Planner, a: Allocator, lock_timeout: bool) !Result(?Cmd) {
        const l = self.site().logsOn() orelse return .{ .ok = null };
        const r = l.rotate orelse return .{ .ok = null };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            tools.Tool.eb_keep_logs.bin(self.site()),
            "rotate",
            self.site().filesystems.log_root,
            "--compress-after",
            try std.fmt.allocPrint(a, "{d}", .{r.compress_after_days}),
        });
        if (r.delete_after_days) |d| {
            try argv.appendSlice(a, &.{ "--delete-after", try std.fmt.allocPrint(a, "{d}", .{d}) });
        }
        if (lock_timeout) try argv.appendSlice(a, &.{ "--lock-timeout", "0" });
        const w = switch (try self.wrapped(a, .short, "logs", argv.items, false)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        var env: resolve.EnvMap = .{};
        try env.put(a, "TZ", "UTC");
        return .{ .ok = .{
            .name = "rotate",
            .argv = w,
            .env = env,
            .note = if (lock_timeout)
                "without --lock-timeout 0 when `eb-keep-logs --help` does not list it, as in eb-keep-logs 0.2.1"
            else
                null,
        } };
    }

    pub fn checksReason(self: *const Planner, any_staged: bool) []const u8 {
        const c = self.site().checksOn() orelse return "not configured";
        const cmd = c.command orelse return "not configured";
        if (std.mem.trim(u8, cmd, " \t\r\n").len == 0) return "not configured";
        if (std.mem.eql(u8, c.when, "staged") and !any_staged) return "no staged rebuild in this list";
        return "not configured";
    }

    pub fn checkCmd(self: *const Planner, a: Allocator, any_staged: bool) !Result(?Cmd) {
        const c = self.site().checksOn() orelse return .{ .ok = null };
        const cmd_str = c.command orelse return .{ .ok = null };
        if (std.mem.trim(u8, cmd_str, " \t\r\n").len == 0) return .{ .ok = null };
        if (std.mem.eql(u8, c.when, "staged") and !any_staged) return .{ .ok = null };

        var env: resolve.EnvMap = .{};
        try env.put(a, "EB_PIPELINE_CHECK_SOFTWARE", try self.scope.softwareRoot(a));
        try env.put(a, "EB_PIPELINE_CHECK_MODULES", try self.scope.modulesRoot(a));
        try env.put(a, "EB_PIPELINE_CHECK_RUN_ID", self.scope.run_id);
        try env.put(a, "EB_PIPELINE_CHECK_LOG_DIR", try self.scope.logDir(a));
        try env.put(a, "EB_PIPELINE_CHECK_STAGED", if (any_staged) "1" else "0");

        const inner = switch (try list_mod.splitArgs(a, cmd_str)) {
            .ok => |v| v,
            .err => |msg| return .{ .err = Fail.usage(msg) },
        };
        const lr = try self.scope.launchWith(a, .short, "checks", null);
        const launch = switch (lr) {
            .ok => |v| v,
            .err => |m| return .{ .err = Fail.usage(m) },
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, launch);
        try argv.appendSlice(a, try self.scope.moduleWrap(a));
        try argv.appendSlice(a, try self.offlineInner(a, "checks", inner));
        return .{ .ok = .{
            .name = "check",
            .argv = try argv.toOwnedSlice(a),
            .env = env,
            .note = try std.fmt.allocPrint(a, "when={s}", .{c.when}),
        } };
    }

    const ElfRel = struct {
        path: []const u8,
        owned: ?[]u8 = null,
    };

    /// EasyBuild installs under `<name>/<full version>`, which can differ from the module path taken from the easyconfig file name.
    fn elfInstallRel(a: Allocator, easyconfig: []const u8, fallback: []const u8) !ElfRel {
        const text = eb.readTextFile(a, easyconfig, 8 * 1024 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .path = fallback },
        };
        defer a.free(text);
        if (try licence.installSubdir(a, text)) |sub| return .{ .path = sub, .owned = sub };
        return .{ .path = fallback };
    }

    pub fn verificationCmds(self: *const Planner, a: Allocator) !Result([]const Cmd) {
        if (!self.verify_package_plan and !self.verify_elf) return .{ .ok = &.{} };
        const input = self.package_plan_input orelse return .{ .ok = &.{} };
        var out: std.ArrayList(Cmd) = .empty;
        const ecosystem: []const package_plan.Verification = if (self.verify_package_plan) input.verification else &.{};
        for (ecosystem) |chk| {
            const mod = (try chk.module(a)) orelse {
                const rec = switch (chk) {
                    .pip => |p| p.recipe,
                    .r => |r| r.recipe,
                };
                return .{ .err = Fail.usage(try std.fmt.allocPrint(a, "package-plan recipe has no conventional EasyBuild name: {s}", .{rec})) };
            };

            var inner: std.ArrayList([]const u8) = .empty;
            switch (chk) {
                .pip => try inner.appendSlice(a, &.{ "pip", "check" }),
                .r => |r| try inner.appendSlice(a, &.{ "Rscript", "--vanilla", "-e", package_plan.R_DESCRIPTION_CHECK, r.package }),
            }

            var mods_buf: std.ArrayList(u8) = .empty;
            for (self.site().modules.init) |m| {
                if (mods_buf.items.len > 0) try mods_buf.append(a, ' ');
                try mods_buf.appendSlice(a, m);
            }
            if (mods_buf.items.len > 0) try mods_buf.append(a, ' ');
            try mods_buf.appendSlice(a, mod);

            var env: resolve.EnvMap = .{};
            try env.put(a, "EB_PIPELINE_MODULES", try mods_buf.toOwnedSlice(a));

            const lr = try self.scope.launchWith(a, .short, "verification", null);
            const launch = switch (lr) {
                .ok => |v| v,
                .err => |m| return .{ .err = Fail.usage(m) },
            };
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, launch);
            // Always wrap with native `__module-exec` (Lmod via zig_common.lmod, zero bash -c!).
            try argv.appendSlice(a, try self.scope.moduleWrapAlways(a));
            try argv.appendSlice(a, inner.items);

            const name = switch (chk) {
                .pip => try std.fmt.allocPrint(a, "pip-check:{s}", .{mod}),
                .r => try std.fmt.allocPrint(a, "r-description-check:{s}", .{mod}),
            };
            try out.append(a, .{
                .name = name,
                .argv = try argv.toOwnedSlice(a),
                .env = env,
                .note = try std.fmt.allocPrint(a, "loads {s}", .{mod}),
            });
        }
        if (self.verify_elf) {
            // EESSI-extend replaces EASYBUILD_INSTALLPATH after the modules load.
            const fallback_software = if (self.stagedRootsFromNode()) NODE_SOFTWARE else try self.scope.softwareRoot(a);
            const install = self.scope.installPrefix();
            var seen: std.ArrayList([]const u8) = .empty;
            for (input.lines) |line| {
                const mod = (try eb.moduleRel(a, line.easyconfig)) orelse {
                    return .{ .err = Fail.usage(try std.fmt.allocPrint(a, "package-plan recipe has no conventional EasyBuild name: {s}", .{line.easyconfig})) };
                };
                const software = try lineSoftwareRoot(a, line.args, fallback_software);
                const rel = try elfInstallRel(a, line.easyconfig, mod);
                defer if (rel.owned) |owned| a.free(owned);
                const prefix = try std.fs.path.join(a, &.{ software, rel.path });
                var dup = false;
                for (seen.items) |prev| {
                    if (std.mem.eql(u8, prev, prefix)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                try seen.append(a, prefix);

                var mods_buf: std.ArrayList(u8) = .empty;
                for (self.site().modules.init) |m| {
                    if (mods_buf.items.len > 0) try mods_buf.append(a, ' ');
                    try mods_buf.appendSlice(a, m);
                }
                if (mods_buf.items.len > 0) try mods_buf.append(a, ' ');
                try mods_buf.appendSlice(a, mod);

                var env: resolve.EnvMap = .{};
                try env.put(a, "EB_PIPELINE_MODULES", try mods_buf.toOwnedSlice(a));

                const lr = try self.scope.launchWith(a, .short, "verification", null);
                const launch = switch (lr) {
                    .ok => |v| v,
                    .err => |m| return .{ .err = Fail.usage(m) },
                };
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(a, launch);
                try argv.appendSlice(a, try self.scope.moduleWrapAlways(a));
                try argv.appendSlice(a, &.{
                    self.scope.self_bin,
                    "__elf-check",
                    "--prefix",
                    prefix,
                    "--allow",
                    self.elf_root,
                    "--allow",
                    install,
                });
                try out.append(a, .{
                    .name = try std.fmt.allocPrint(a, "elf-check:{s}", .{mod}),
                    .argv = try argv.toOwnedSlice(a),
                    .env = env,
                    .note = try std.fmt.allocPrint(a, "loads {s}", .{mod}),
                });
            }
        }
        return .{ .ok = try out.toOwnedSlice(a) };
    }

    pub fn cacheCmd(self: *const Planner, a: Allocator) !Result(?Cmd) {
        const c = self.site().cachesOn() orelse return .{ .ok = null };
        if (c.command == null and c.finalize.len == 0) return .{ .ok = null };
        var found_entry: ?schema.CacheTarget = null;
        for (c.targets) |t| {
            if (std.mem.eql(u8, t.target, self.scope.target.name)) {
                found_entry = t;
                break;
            }
        }
        const entry = found_entry orelse return .{ .ok = null };
        var env: resolve.EnvMap = .{};
        try env.put(a, "EB_PIPELINE_CACHE_CONFIG", entry.config);
        if (c.bindings) |b| try env.put(a, "EB_PIPELINE_CACHE_BINDINGS", b);
        if (entry.init_module orelse c.init_module) |m| try env.put(a, "EB_PIPELINE_CACHE_INIT_MODULE", m);
        if (entry.config_sha256) |s| try env.put(a, "EB_PIPELINE_CACHE_CONFIG_SHA256", s);
        if (c.bindings_sha256) |s| try env.put(a, "EB_PIPELINE_CACHE_BINDINGS_SHA256", s);
        if (c.modules.len > 0) try env.put(a, "EB_PIPELINE_CACHE_MODULES", try joinWords(a, c.modules));
        if (entry.keep_env.len > 0) try env.put(a, "EB_PIPELINE_CACHE_KEEP_ENV", try joinWords(a, entry.keep_env));
        if (self.site().modules.env.len > 0) {
            try env.put(a, "EB_PIPELINE_CACHE_MODULE_ENV", try moduleEnvJson(a, self.site().modules.env));
        }

        const inner: []const []const u8 = blk: {
            if (c.command) |cmd_str| {
                switch (try list_mod.splitArgs(a, cmd_str)) {
                    .ok => |v| break :blk v,
                    .err => |msg| return .{ .err = Fail.usage(msg) },
                }
            }
            var v: std.ArrayList([]const u8) = .empty;
            try v.appendSlice(a, &.{ self.scope.self_bin, "exec", "cache-finalize", "--" });
            try v.appendSlice(a, c.finalize);
            break :blk try v.toOwnedSlice(a);
        };
        const lr = try self.scope.launchWith(a, .cache, "caches", entry.alloc);
        const launch = switch (lr) {
            .ok => |v| v,
            .err => |m| return .{ .err = Fail.usage(m) },
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, launch);
        try argv.appendSlice(a, try self.scope.moduleWrap(a));
        try argv.appendSlice(a, try self.offlineInner(a, "caches", inner));
        return .{ .ok = .{
            .name = "cache",
            .argv = try argv.toOwnedSlice(a),
            .env = env,
        } };
    }

    /// Emit a signed per-shard module inventory after a clean build when
    /// `[inventory]` is enabled, so login nodes can answer `eb-stack where`.
    pub fn inventoryCmd(self: *const Planner, a: Allocator) !Result(?Cmd) {
        const inv = self.site().inventoryOn() orelse return .{ .ok = null };
        const out_dir = inv.out_dir orelse return .{ .ok = null };
        if (std.mem.trim(u8, out_dir, " \t\r\n").len == 0) return .{ .ok = null };

        const modules_dir = if (inv.modules_dir) |md|
            md
        else
            try std.fmt.allocPrint(a, "{s}/all", .{try self.scope.modulesRoot(a)});
        const shard = if (inv.shard) |sh|
            (if (std.mem.trim(u8, sh, " \t\r\n").len > 0) sh else self.scope.run_id)
        else
            self.scope.run_id;

        var inner: std.ArrayList([]const u8) = .empty;
        try inner.appendSlice(a, &.{ tools.Tool.eb_where.bin(self.site()), "emit" });
        try inner.appendSlice(a, &.{
            "--target",
            self.scope.target.name,
            "--shard",
            shard,
            "--modules-dir",
            modules_dir,
            "--out-dir",
            out_dir,
        });
        if (inv.scope) |sc| try inner.appendSlice(a, &.{ "--scope", sc });
        if (inv.key) |k| try inner.appendSlice(a, &.{ "--key", k });

        const lr = try self.scope.launchWith(a, .short, "inventory", null);
        const launch = switch (lr) {
            .ok => |v| v,
            .err => |m| return .{ .err = Fail.usage(m) },
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, launch);
        try argv.appendSlice(a, inner.items);
        return .{ .ok = .{
            .name = "inventory",
            .argv = try argv.toOwnedSlice(a),
        } };
    }
};

// ---------- Pure helpers ----------

fn flagValue(args: []const []const u8, i: usize, arg: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') return arg[name.len + 1 ..];
    if (std.mem.eql(u8, arg, name) and i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') return args[i + 1];
    return null;
}

const InstallRoots = struct {
    base: ?[]const u8 = null,
    software: ?[]const u8 = null,
    modules: ?[]const u8 = null,
    malformed: bool = false,

    fn validForSwap(self: InstallRoots) bool {
        if (self.malformed) return false;
        const sw = self.software orelse return self.modules == null;
        const mods = self.modules orelse return false;
        return !insideRoot(sw, mods) and !insideRoot(mods, sw);
    }
};

fn insideRoot(path: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

fn absoluteRoot(value: []const u8) bool {
    if (value.len < 2 or value[0] != '/') return false;
    var parts = std.mem.splitScalar(u8, value[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Apply the per-directory options before falling back to the common prefix.
/// The staged worker removes these options from the inner EasyBuild command.
fn explicitRoots(args: []const []const u8) InstallRoots {
    var values = [_]?[]const u8{ null, null, null };
    var bad = false;
    for (args, 0..) |arg, i| {
        for ([_][]const u8{ "--installpath", "--installpath-software", "--installpath-modules" }, 0..) |name, slot| {
            const raw = flagValue(args, i, arg, name) orelse {
                if (std.mem.eql(u8, arg, name)) bad = true;
                continue;
            };
            const path = std.mem.trimEnd(u8, raw, "/");
            if (!absoluteRoot(path)) bad = true;
            if (path.len != 0) values[slot] = path;
            break;
        }
    }
    return .{ .base = values[0], .software = values[1], .modules = values[2], .malformed = bad };
}

fn installRoots(a: Allocator, args: []const []const u8) Allocator.Error!InstallRoots {
    var roots = explicitRoots(args);
    if (roots.base) |base| {
        if (roots.software == null) roots.software = try std.fmt.allocPrint(a, "{s}/software", .{base});
        if (roots.modules == null) roots.modules = try std.fmt.allocPrint(a, "{s}/modules", .{base});
    }
    return roots;
}

/// Software root for one package-plan line.
/// EasyBuild uses the last `--installpath-software` when the line sets one, else `software` under the last `--installpath`, else `default_root`.
pub fn lineSoftwareRoot(a: Allocator, args: []const []const u8, default_root: []const u8) Allocator.Error![]const u8 {
    const roots = explicitRoots(args);
    if (roots.software) |sw| return try a.dupe(u8, sw);
    if (roots.base) |base| return try std.fmt.allocPrint(a, "{s}/software", .{base});
    return try a.dupe(u8, default_root);
}

pub fn wantsRebuild(line: list_mod.ListLine) bool {
    for (line.args) |a| {
        if (std.mem.eql(u8, a, "--rebuild") or std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "--force")) return true;
    }
    return false;
}

pub fn lineForces(line: list_mod.ListLine) bool {
    for (line.args) |a| {
        if (std.mem.startsWith(u8, a, "--rebuild") or std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-f")) return true;
    }
    return false;
}

pub fn validJobId(s: []const u8) bool {
    if (s.len == 0 or s[0] == '0') return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Why `line`, as the build list has it, is refused by `list.refuse_written`,
/// or null. Run it on the list as read, before `run --force` adds its `-f`.
pub fn writtenRefusal(a: Allocator, policy: *const schema.ListPolicy, line: list_mod.ListLine) !?[]u8 {
    for (line.args) |word| {
        const name = if (std.mem.startsWith(u8, word, "--")) blk: {
            if (std.mem.indexOfScalar(u8, word, '=')) |eq| break :blk word[0..eq];
            break :blk word;
        } else word;
        for (policy.refuse_written) |r| {
            if (std.mem.eql(u8, r, name)) {
                return try std.fmt.allocPrint(
                    a,
                    "build list line `{s}`: `{s}` is written in the list, which list.refuse_written refuses; `run --force` forces a line for one run, so take the flag out of the list",
                    .{ line.raw, name },
                );
            }
        }
    }
    return null;
}

pub fn lineRefusal(a: Allocator, policy: *const schema.ListPolicy, line: list_mod.ListLine) !?[]u8 {
    if (policy.allowed_options) |allowed| {
        if (std.mem.startsWith(u8, line.easyconfig, "-")) {
            return try std.fmt.allocPrint(
                a,
                "build list line `{s}`: the first word is the easyconfig, and `{s}` is an option, which list.allowed_options refuses there",
                .{ line.raw, line.easyconfig },
            );
        }
        for (line.args) |word| {
            if (!std.mem.startsWith(u8, word, "-")) {
                return try std.fmt.allocPrint(
                    a,
                    "build list line `{s}`: `{s}` follows the easyconfig and is not an option, which list.allowed_options refuses; write the value of an option as NAME=VALUE",
                    .{ line.raw, word },
                );
            }
            const name = if (std.mem.startsWith(u8, word, "--")) blk: {
                if (std.mem.indexOfScalar(u8, word, '=')) |eq| break :blk word[0..eq];
                break :blk word;
            } else word;

            var ok = false;
            if (!std.mem.eql(u8, name, "--")) {
                for (allowed) |al| {
                    if (std.mem.eql(u8, al, name)) {
                        ok = true;
                        break;
                    }
                }
            }
            if (!ok) {
                return try std.fmt.allocPrint(
                    a,
                    "build list line `{s}`: option `{s}` is not in list.allowed_options",
                    .{ line.raw, name },
                );
            }
        }
    }
    if (policy.easyconfig_trees) |trees| {
        if (!easyconfigInTrees(trees, line.easyconfig)) {
            return try std.fmt.allocPrint(
                a,
                "build list line `{s}`: easyconfig `{s}` is neither a file name nor a path under list.easyconfig_trees",
                .{ line.raw, line.easyconfig },
            );
        }
    }
    return null;
}

fn easyconfigInTrees(trees: []const []const u8, easyconfig: []const u8) bool {
    if (std.mem.indexOfScalar(u8, easyconfig, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, easyconfig, '/') == null) {
        if (easyconfig.len == 0 or std.mem.eql(u8, easyconfig, ".") or std.mem.eql(u8, easyconfig, "..")) return false;
        return !std.mem.startsWith(u8, easyconfig, "-");
    }
    if (easyconfig[0] != '/') return false;
    var it = std.mem.splitScalar(u8, easyconfig, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    for (trees) |tree| {
        const t = std.mem.trimEnd(u8, tree, "/");
        if (t.len == 0) {
            if (easyconfig[0] == '/') return true;
        } else if (std.mem.startsWith(u8, easyconfig, t) and (easyconfig.len == t.len or easyconfig[t.len] == '/')) {
            return true;
        }
    }
    return false;
}

fn chainHooks(a: Allocator, options: []const []const u8, chain: []const u8) !struct {
    options: []const []const u8,
    site: ?[]const u8,
} {
    var out: std.ArrayList([]const u8) = .empty;
    var site_hook: ?[]const u8 = null;
    var i: usize = 0;
    while (i < options.len) : (i += 1) {
        const o = options[i];
        if (std.mem.startsWith(u8, o, "--hooks=")) {
            site_hook = o["--hooks=".len..];
        } else if (std.mem.eql(u8, o, "--hooks")) {
            if (i + 1 < options.len) {
                i += 1;
                site_hook = options[i];
            }
        } else {
            try out.append(a, o);
        }
    }
    try out.append(a, try std.fmt.allocPrint(a, "--hooks={s}", .{chain}));
    return .{ .options = try out.toOwnedSlice(a), .site = site_hook };
}

fn pushEbLine(a: Allocator, argv: *std.ArrayList([]const u8), easyconfig: []const u8, options: []const []const u8) !void {
    if (std.mem.startsWith(u8, easyconfig, "-")) {
        try argv.appendSlice(a, options);
        try argv.append(a, "--");
        try argv.append(a, easyconfig);
    } else {
        try argv.append(a, easyconfig);
        try argv.appendSlice(a, options);
    }
}

pub fn withoutRobot(a: Allocator, args: []const []const u8) ![]const []const u8 {
    var robot: ?[]const u8 = null;
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--robot")) {
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                robot = args[i];
            } else {
                robot = "";
            }
        } else if (std.mem.startsWith(u8, arg, "--robot=")) {
            robot = arg["--robot=".len..];
        } else {
            try out.append(a, arg);
        }
    }
    const lead = if (robot) |r| (if (r.len > 0) r else return try out.toOwnedSlice(a)) else return try out.toOwnedSlice(a);
    var last_rp: ?usize = null;
    for (out.items, 0..) |x, idx| {
        if (std.mem.startsWith(u8, x, "--robot-paths=")) last_rp = idx;
    }
    if (last_rp) |idx| {
        out.items[idx] = try std.fmt.allocPrint(a, "--robot-paths={s}:{s}", .{ lead, out.items[idx]["--robot-paths=".len..] });
    } else {
        try out.append(a, try std.fmt.allocPrint(a, "--robot-paths={s}:", .{lead}));
    }
    return try out.toOwnedSlice(a);
}

fn probeNumber(text: []const u8) error{IncompleteProbe}!usize {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.IncompleteProbe;
    return std.fmt.parseInt(usize, text, 10) catch error.IncompleteProbe;
}

/// EasyBuild prints one row per missing module. Terminal formatting can
/// wrap a row before the parenthesis or in the middle of the basename.
/// Check the report count before deduplicating the fetch operands.
pub fn missingRecipes(a: Allocator, output: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(a);
    var expected: ?usize = null;
    var rows: usize = 0;
    var legacy_list = false;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const suffix = " required modules missing:";
        if (std.mem.endsWith(u8, line, suffix) or std.mem.eql(u8, line, "No missing modules!")) {
            if (rows != 0 or row.items.len != 0 or expected != null) return error.IncompleteProbe;
            if (std.mem.eql(u8, line, "No missing modules!")) {
                expected = 0;
            } else {
                var counts = std.mem.splitSequence(u8, line[0 .. line.len - suffix.len], " out of ");
                const n = try probeNumber(counts.first());
                const total = try probeNumber(counts.next() orelse return error.IncompleteProbe);
                if (counts.next() != null or n > total) return error.IncompleteProbe;
                expected = n;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "* ")) {
            if (row.items.len != 0) return error.IncompleteProbe;
            try row.appendSlice(a, line[2..]);
        } else if (row.items.len != 0) {
            if (line.len == 0 or std.mem.startsWith(u8, line, "==") or line[0] == '*') return error.IncompleteProbe;
            if (std.mem.indexOfScalar(u8, row.items, '(') == null and line[0] != '(') return error.IncompleteProbe;
            try row.appendSlice(a, line);
        } else {
            if (std.mem.eql(u8, line, "== found missing modules")) legacy_list = true;
            continue;
        }
        if (row.items.len > 4096) return error.IncompleteProbe;
        if (!std.mem.endsWith(u8, row.items, ")")) continue;
        const inner = row.items[0 .. row.items.len - 1];
        const open = std.mem.lastIndexOfScalar(u8, inner, '(') orelse return error.IncompleteProbe;
        const file = inner[open + 1 ..];
        if (open == 0 or !isOneName(file) or file.len <= 3 or !std.mem.endsWith(u8, file, ".eb")) return error.IncompleteProbe;
        for (file) |c| if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return error.IncompleteProbe;
        rows += 1;
        var dup = false;
        for (out.items) |prev| if (std.mem.eql(u8, prev, file)) {
            dup = true;
            break;
        };
        if (!dup) try out.append(a, try a.dupe(u8, file));
        row.clearRetainingCapacity();
    }
    if (row.items.len != 0 or rows != (expected orelse rows)) return error.IncompleteProbe;
    if (expected == null and rows == 0 and !legacy_list) return error.IncompleteProbe;
    return try out.toOwnedSlice(a);
}

fn sortStrs(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
}

fn joinWords(a: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (parts, 0..) |p, i| {
        if (i > 0) try buf.append(a, ' ');
        try buf.appendSlice(a, p);
    }
    return buf.toOwnedSlice(a);
}

/// Compact JSON of `[[modules.env]]`, field order matching serde.
fn moduleEnvJson(a: Allocator, entries: []const schema.ModuleEnv) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (entries, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"module\":");
        try eb.writeJsonString(&out, a, e.module);
        try out.appendSlice(a, ",\"provider\":");
        if (e.provider) |p| {
            try eb.writeJsonString(&out, a, p);
        } else {
            try out.appendSlice(a, "null");
        }
        try out.appendSlice(a, ",\"reason\":");
        try eb.writeJsonString(&out, a, e.reason);
        try out.appendSlice(a, ",\"set\":");
        var keys: std.ArrayList([]const u8) = .empty;
        for (e.set.entries) |kv| try keys.append(a, kv.key);
        sortStrs(keys.items);
        if (keys.items.len == 0) {
            try out.appendSlice(a, "{}");
        } else {
            try out.append(a, '{');
            for (keys.items, 0..) |k, ki| {
                if (ki > 0) try out.append(a, ',');
                try eb.writeJsonString(&out, a, k);
                try out.append(a, ':');
                try eb.writeJsonString(&out, a, e.set.get(k).?);
            }
            try out.append(a, '}');
        }
        try out.append(a, '}');
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

fn stemOf(easyconfig: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |sl| easyconfig[sl + 1 ..] else easyconfig;
    return if (std.mem.endsWith(u8, base, ".eb")) base[0 .. base.len - 3] else base;
}

pub const StemSeq = struct {
    counts: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn next(self: *StemSeq, a: Allocator, easyconfig: []const u8) ![]u8 {
        const s = stemOf(easyconfig);
        const gop = try self.counts.getOrPut(a, s);
        if (!gop.found_existing) {
            gop.value_ptr.* = 1;
            return try a.dupe(u8, s);
        }
        gop.value_ptr.* += 1;
        return try std.fmt.allocPrint(a, "{s}.{d}", .{ s, gop.value_ptr.* });
    }
};

pub fn resumeEasyconfigTrees(site: *const schema.Site) []const []const u8 {
    if (site.resume_cfg) |r| {
        if (r.enabled and r.easyconfigs.len > 0) return r.easyconfigs;
    }
    if (site.shards) |sh| return sh.easyconfigs;
    return &.{};
}

pub fn resumeRoots(a: Allocator, lines: []const list_mod.ListLine) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |l| {
        const pkg = try eb.packageOf(a, l.easyconfig);
        if (pkg.name.len == 0) continue;
        const root = if (pkg.version) |v|
            try std.fmt.allocPrint(a, "{s}=={s}", .{ pkg.name, v })
        else
            try a.dupe(u8, pkg.name);
        var dup = false;
        for (out.items) |prev| if (std.mem.eql(u8, prev, root)) {
            dup = true;
            break;
        };
        if (!dup) try out.append(a, root);
    }
    return try out.toOwnedSlice(a);
}

fn shellQuoteWord(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (s.len == 0) return try a.dupe(u8, "''");
    var bare = true;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_./:=+,@", c) != null)) {
            bare = false;
            break;
        }
    }
    if (bare) return try a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(a, "'\\''");
        } else {
            try out.append(a, c);
        }
    }
    try out.append(a, '\'');
    return out.toOwnedSlice(a);
}

/// Render a command as one shell-quoted line (matches `plan::shell_line`).
pub fn shellLine(a: Allocator, c: *const Cmd) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const keys = try c.env.sortedKeys(a);
    for (keys) |k| {
        try out.appendSlice(a, k);
        try out.append(a, '=');
        try out.appendSlice(a, try shellQuoteWord(a, c.env.get(k).?));
        try out.append(a, ' ');
    }
    for (c.argv, 0..) |arg, idx| {
        if (idx > 0) try out.append(a, ' ');
        try out.appendSlice(a, try shellQuoteWord(a, arg));
    }
    return out.toOwnedSlice(a);
}

/// Refuse a plan whose `[modules] init` names an EESSI generation other than
/// the one the target's watch record was built against.
pub fn refuseMixedGeneration(a: Allocator, p: *const Planner) !?Fail {
    if (p.site().watchOn() == null) return null;
    const loaded = eessi.lastInitGeneration(p.site().modules.init) orelse return null;
    const dir = (try p.scope.watchStateDir(a)) orelse return null;
    const state_file = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, p.scope.target.name });
    const text = eb.readTextFile(a, state_file, 32 * 1024 * 1024) catch |err| {
        if (err == error.NotFound) return null;
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ state_file, @errorName(err) }));
    };
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| {
        return Fail.failed(try std.fmt.allocPrint(a, "cannot parse {s}: {s}", .{ state_file, @errorName(err) }));
    };
    if (val != .object) return null;
    const inst_v = val.object.get("installs") orelse return null;
    if (inst_v != .object or inst_v.object.count() == 0) return null;

    const total = inst_v.object.count();
    var other_count: usize = 0;
    const Pair = struct { v: []const u8, s: []const u8 };
    var seen: std.ArrayList(Pair) = .empty;

    var keys: std.ArrayList([]const u8) = .empty;
    var it = inst_v.object.iterator();
    while (it.next()) |e| try keys.append(a, e.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    for (keys.items) |k| {
        const iv = inst_v.object.get(k).?;
        if (iv != .object) continue;
        const ev = if (iv.object.get("eessi_version")) |v| (if (v == .string) v.string else "") else "";
        const sd = if (iv.object.get("software_subdir")) |v| (if (v == .string) v.string else "") else "";
        if (!std.mem.eql(u8, ev, loaded)) {
            other_count += 1;
            var dup = false;
            for (seen.items) |pr| {
                if (std.mem.eql(u8, pr.v, ev) and std.mem.eql(u8, pr.s, sd)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try seen.append(a, .{ .v = ev, .s = sd });
        }
    }
    if (other_count == 0) return null;

    var recorded: std.ArrayList(u8) = .empty;
    for (seen.items, 0..) |pr, i| {
        if (i > 0) try recorded.appendSlice(a, ", ");
        try recorded.print(a, "EESSI {s} {s}", .{ pr.v, pr.s });
    }
    return Fail.refused(try std.fmt.allocPrint(
        a,
        "target {s} loads EESSI {s} in [modules] init, and {d} of {d} recorded installs were built against {s}; a build into this prefix would mix the two. Give the new EESSI its own prefix. eb-stack stack gap --out-dir DIR writes roots.txt, the easyconfigs the new version lacks, and eb-pipeline plan --list DIR/roots.txt plans that list. Then record the new prefix with watch --adopt",
        .{ p.scope.target.name, loaded, other_count, total, recorded.items },
    ));
}

/// Build the whole plan for one target and list.
pub fn buildPlan(
    a: Allocator,
    p: *const Planner,
    lines: []const list_mod.ListLine,
    shard_units: ?[]const Unit,
) !Result(Plan) {
    if (try refuseMixedGeneration(a, p)) |f| return .{ .err = f };
    const site = p.site();
    const phase_env = try p.scope.env(a);
    var phases: std.ArrayList(PlanPhase) = .empty;

    // 1. preflight
    const needed_raw = try tools.needed(a, site);
    var needed: std.ArrayList(tools.Tool) = .empty;
    try needed.appendSlice(a, needed_raw);
    if (p.offline_bundle != null) {
        var has_stack = false;
        for (needed.items) |t| if (t == .eb_stack) {
            has_stack = true;
            break;
        };
        if (!has_stack) try needed.append(a, .eb_stack);
    }
    var probes: std.ArrayList(Cmd) = .empty;
    for (needed.items) |t| {
        const min = t.minVersion(site);
        if (min == null and !(p.offline_bundle != null and t == .eb_stack)) continue;
        const pv = try a.alloc([]const u8, 2);
        pv[0] = t.bin(site);
        pv[1] = "--version";
        try probes.append(a, .{
            .name = try std.fmt.allocPrint(a, "probe:{s}", .{t.key()}),
            .argv = pv,
            .note = if (min) |m| try std.fmt.allocPrint(a, "min_version {s}", .{m}) else null,
        });
    }
    try phases.append(a, .{
        .name = "preflight",
        .status = "planned",
        .commands = try probes.toOwnedSlice(a),
    });

    // 2. licences
    if (site.licencesOn() != null) {
        try phases.append(a, .{ .name = "licences", .status = "planned" });
    } else {
        try phases.append(a, .{ .name = "licences", .status = "not configured", .reason = "not configured" });
    }

    // 3. select + validate lines + shard
    const sel_res = switch (try p.selectLines(a, lines)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const kept = sel_res.kept;
    const deselected = sel_res.deselected;

    for (kept) |l| {
        if (try p.checkLine(a, l)) |f| return .{ .err = f };
    }
    if (shard_units) |su| {
        for (su) |u| for (u.lines) |l| {
            if (try p.checkLine(a, l)) |f| return .{ .err = f };
        };
    }

    const boundary = (if (site.resumeOn()) |r| r.shards >= 2 else false) and site.shardsOn() == null;
    if (site.shardsOn() != null or boundary) {
        for (kept) |l| {
            var split = std.mem.tokenizeAny(u8, l.raw, " \t\r\n");
            var match = true;
            if (split.next()) |w0| {
                if (!std.mem.eql(u8, w0, l.easyconfig)) match = false;
            } else match = false;
            if (match) {
                for (l.args) |arg| {
                    if (split.next()) |wn| {
                        if (!std.mem.eql(u8, wn, arg)) {
                            match = false;
                            break;
                        }
                    } else {
                        match = false;
                        break;
                    }
                }
            }
            if (match and split.next() != null) match = false;
            if (!match) {
                const ending: []const u8 = if (site.shardsOn() != null)
                    "or run without [shards]"
                else
                    "or set [resume] shards below 2";
                return .{ .err = Fail.usage(try std.fmt.allocPrint(
                    a,
                    "build list line `{s}`: stack shard reads words split on white space, and those words are not this line's arguments; write each argument without a space or a quote, {s}",
                    .{ l.raw, ending },
                )) };
            }
        }
    }

    var shard_cmds: std.ArrayList(Cmd) = .empty;
    if (kept.len > 0 and site.resumeOn() != null) {
        switch (try p.orderCmd(a, kept)) {
            .ok => |c| try shard_cmds.append(a, c),
            .err => |f| return .{ .err = f },
        }
    }
    if (site.shardsOn() != null) {
        switch (try p.shardCmd(a)) {
            .ok => |c| try shard_cmds.append(a, c),
            .err => |f| return .{ .err = f },
        }
    } else if (boundary and kept.len > 0) {
        switch (try p.boundaryShardCmd(a)) {
            .ok => |c| try shard_cmds.append(a, c),
            .err => |f| return .{ .err = f },
        }
    }

    if (shard_units != null) {
        try phases.append(a, .{ .name = "shard", .status = "reused", .reason = "using the supplied shard plan" });
    } else if (shard_cmds.items.len == 0) {
        try phases.append(a, .{ .name = "shard", .status = "not configured", .reason = "not configured" });
    } else {
        try phases.append(a, .{
            .name = "shard",
            .status = "planned",
            .role = resolve.Role.plan.name(),
            .env = phase_env,
            .commands = try shard_cmds.toOwnedSlice(a),
        });
    }

    var units_list: std.ArrayList(Unit) = .empty;
    if (shard_units) |su| {
        if (su.len == 0 and kept.len > 0) {
            return .{ .err = Fail.usage(try a.dupe(u8, "supplied shard plan names no unit, so the kept list is not built")) };
        }
        try units_list.appendSlice(a, su);
    } else if (!(p.scope.target.select != null and kept.len == 0)) {
        try units_list.append(a, .{
            .name = "all",
            .kind = .all,
            .role = .build,
            .lines = kept,
        });
    }
    const units = units_list.items;

    var seq: StemSeq = .{};
    var stems: std.ArrayList([]const []const u8) = .empty;
    for (units) |u| {
        var u_stems: std.ArrayList([]const u8) = .empty;
        for (u.lines) |l| try u_stems.append(a, try seq.next(a, l.easyconfig));
        try stems.append(a, try u_stems.toOwnedSlice(a));
    }

    // 4. sources
    if (site.sourcesOn() != null) {
        var offline_lines: std.ArrayList(list_mod.ListLine) = .empty;
        for (units) |u| try offline_lines.appendSlice(a, u.lines);
        var cmds: std.ArrayList(Cmd) = .empty;
        switch (try p.offlinePlannerCmds(a, offline_lines.items)) {
            .ok => |oc| try cmds.appendSlice(a, oc),
            .err => |f| return .{ .err = f },
        }
        for (units, stems.items) |u, ss| {
            for (u.lines, ss) |l, s| {
                switch (try p.prefetchCmd(a, l, s, u.role)) {
                    .ok => |c| try cmds.append(a, c),
                    .err => |f| return .{ .err = f },
                }
            }
        }
        try phases.append(a, .{
            .name = "sources",
            .status = "planned",
            .role = resolve.Role.short.name(),
            .env = phase_env,
            .commands = try cmds.toOwnedSlice(a),
        });
    } else {
        try phases.append(a, .{ .name = "sources", .status = "not configured", .reason = "not configured" });
    }

    // 5. admission
    if (site.admissionOn()) |adm| {
        if (!adm.observesQuota() or adm.reservations == null) {
            if (adm.required) {
                try phases.append(a, .{
                    .name = "admission",
                    .status = "refused",
                    .reason = "admission.required is set but the quota source (quota_gpfs or quota_json) or reservations is missing",
                });
            } else {
                try phases.append(a, .{ .name = "admission", .status = "not configured", .reason = "not configured" });
            }
        } else {
            var cmds: std.ArrayList(Cmd) = .empty;
            for (units) |u| {
                const fp = u.admittedFootprint(adm.default_footprint);
                switch (try p.admissionCmd(a, u.name, fp)) {
                    .ok => |c| try cmds.append(a, c),
                    .err => |f| return .{ .err = f },
                }
            }
            try phases.append(a, .{
                .name = "admission",
                .status = "planned",
                .role = resolve.Role.short.name(),
                .env = phase_env,
                .commands = try cmds.toOwnedSlice(a),
            });
        }
    } else {
        try phases.append(a, .{ .name = "admission", .status = "not configured", .reason = "not configured" });
    }

    // 6. build
    var build_cmds: std.ArrayList(Cmd) = .empty;
    const keep_failed = if (site.logsOn()) |l| l.keep_failed else false;
    for (units, stems.items) |*u, ss| {
        const all_idx = try a.alloc(usize, u.lines.len);
        for (all_idx, 0..) |*slot, i| slot.* = i;
        for (try p.unitBatches(a, u, all_idx)) |*batch| {
            const indices = try batch.lineIndices(a);
            if (indices.len == 1) {
                const li = indices[0];
                const l = u.lines[li];
                const s = ss[li];
                switch (try p.buildCmd(a, u.role, l, u.execLine(li), s)) {
                    .ok => |c| try build_cmds.append(a, c),
                    .err => |f| return .{ .err = f },
                }
                if (keep_failed) {
                    switch (try p.keepFailedCmd(a, s, "<exit-status>")) {
                        .ok => |c| try build_cmds.append(a, c),
                        .err => |f| return .{ .err = f },
                    }
                }
                switch (try p.licenceApplyCmd(a, l, u.execLine(li), s, "<line-status>", "<exit-status>")) {
                    .ok => |maybe| if (maybe) |c| try build_cmds.append(a, c),
                    .err => |f| return .{ .err = f },
                }
            } else {
                switch (try p.buildBatchCmd(a, u, batch, ss, "eb-pipeline")) {
                    .ok => |c| try build_cmds.append(a, c),
                    .err => |f| return .{ .err = f },
                }
                for (indices) |li| {
                    const l = u.lines[li];
                    const s = ss[li];
                    if (keep_failed) {
                        switch (try p.keepFailedCmd(a, s, "<exit-status>")) {
                            .ok => |c| try build_cmds.append(a, c),
                            .err => |f| return .{ .err = f },
                        }
                    }
                    switch (try p.licenceApplyCmd(a, l, u.execLine(li), s, "<line-status>", "<exit-status>")) {
                        .ok => |maybe| if (maybe) |c| try build_cmds.append(a, c),
                        .err => |f| return .{ .err = f },
                    }
                }
            }
        }
    }
    try phases.append(a, .{
        .name = "build",
        .status = "planned",
        .role = resolve.Role.build.name(),
        .env = phase_env,
        .commands = try build_cmds.toOwnedSlice(a),
    });

    // 7. checks
    var any_staged = false;
    for (units) |u| for (u.lines) |l| {
        if (try p.isStaged(a, l)) any_staged = true;
    };
    switch (try p.checkCmd(a, any_staged)) {
        .ok => |maybe| if (maybe) |c| {
            const arr = try a.alloc(Cmd, 1);
            arr[0] = c;
            try phases.append(a, .{
                .name = "checks",
                .status = "planned",
                .role = resolve.Role.short.name(),
                .env = phase_env,
                .commands = arr,
            });
        } else {
            try phases.append(a, .{ .name = "checks", .status = "not configured", .reason = p.checksReason(any_staged) });
        },
        .err => |f| return .{ .err = f },
    }

    // 8. verification (only when package_plan is present)
    if (p.package_plan_input != null) {
        const vcmds = switch (try p.verificationCmds(a)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        if (p.verify_package_plan or p.verify_elf) {
            try phases.append(a, .{
                .name = "verification",
                .status = "planned",
                .role = resolve.Role.short.name(),
                .env = phase_env,
                .commands = vcmds,
            });
        } else {
            try phases.append(a, .{ .name = "verification", .status = "not configured", .reason = "not requested" });
        }
    }

    // 9. caches
    switch (try p.cacheCmd(a)) {
        .ok => |maybe| if (maybe) |c| {
            const arr = try a.alloc(Cmd, 1);
            arr[0] = c;
            try phases.append(a, .{
                .name = "caches",
                .status = "planned",
                .role = resolve.Role.cache.name(),
                .env = phase_env,
                .commands = arr,
            });
        } else {
            try phases.append(a, .{ .name = "caches", .status = "not configured", .reason = "not configured" });
        },
        .err => |f| return .{ .err = f },
    }

    // 10. inventory (only when configured)
    switch (try p.inventoryCmd(a)) {
        .ok => |maybe| if (maybe) |c| {
            const arr = try a.alloc(Cmd, 1);
            arr[0] = c;
            try phases.append(a, .{
                .name = "inventory",
                .status = "planned",
                .role = resolve.Role.short.name(),
                .env = phase_env,
                .commands = arr,
            });
        },
        .err => |f| return .{ .err = f },
    }

    // 11. logs
    switch (try p.rotateCmd(a, true)) {
        .ok => |maybe| if (maybe) |c| {
            const arr = try a.alloc(Cmd, 1);
            arr[0] = c;
            try phases.append(a, .{
                .name = "logs",
                .status = "planned",
                .role = resolve.Role.short.name(),
                .env = phase_env,
                .commands = arr,
            });
        } else {
            try phases.append(a, .{ .name = "logs", .status = "not configured", .reason = "not configured" });
        },
        .err => |f| return .{ .err = f },
    }

    return .{ .ok = .{
        .site = site.site.name,
        .target = p.scope.target.name,
        .build_type = p.scope.buildName(),
        .run_id = p.scope.run_id,
        .list = p.list_path,
        .package_plan_digest = if (p.package_plan_input) |inp| inp.digest else null,
        .log_dir = try p.scope.logDir(a),
        .lines = lines.len,
        .selected = if (p.scope.target.select != null) kept.len else null,
        .selected_list = try p.selectedListPath(a),
        .phases = try phases.toOwnedSlice(a),
        .deselected = deselected,
    } };
}

// ---------- Reading shard plan.json ----------

/// Whether `exec` is what `eb-stack stack shard --materialize` writes for a
/// line with the words `listed`: `--from-commit` and its value dropped, every
/// other word kept in order, and at most one `--robot-paths=` word added at
/// the end.
fn execArgsMatch(listed: []const []const u8, exec: []const []const u8) bool {
    var j: usize = 0;
    var i: usize = 0;
    while (i < listed.len) : (i += 1) {
        const word = listed[i];
        if (std.mem.startsWith(u8, word, "--from-commit=")) continue;
        if (std.mem.eql(u8, word, "--from-commit")) {
            i += 1;
            continue;
        }
        if (j >= exec.len or !std.mem.eql(u8, exec[j], word)) return false;
        j += 1;
    }
    if (j == exec.len) return true;
    return j + 1 == exec.len and std.mem.startsWith(u8, exec[j], "--robot-paths=");
}

test "Planner.shardDir keeps a resume preview beside the run shard directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = schema.Target{ .name = "cpu" };
    const targets = [_]schema.Target{target};
    const explicit = schema.Site{
        .schema_version = 1,
        .kind = "site",
        .site = .{ .name = "t" },
        .scheduler = .{ .kind = "local" },
        .targets = &targets,
        .filesystems = .{
            .scratch = "/scratch",
            .tmp = "/tmp",
            .build_path = "/build",
            .install_root = "/opt/sw",
            .log_root = "/opt/logs",
            .shard_dir = "/scratch/shards/",
        },
        .modules = .{ .init = &.{} },
    };
    var scope = resolve.Scope{
        .site = &explicit,
        .target = &explicit.targets[0],
        .run_id = "r1",
        .log_stamp = "20260101_000000",
    };
    var planner = Planner.init(scope, "lists/build.list");
    try std.testing.expectEqualStrings("/scratch/shards/r1", try planner.shardDir(arena));
    planner.scope.resume_preview = true;
    try std.testing.expectEqualStrings("/scratch/shards/.resume-preview/r1-resume-preview", try planner.shardDir(arena));

    const fallback = schema.Site{
        .schema_version = 1,
        .kind = "site",
        .site = .{ .name = "t" },
        .scheduler = .{ .kind = "local" },
        .targets = &targets,
        .filesystems = .{
            .scratch = "/scratch",
            .tmp = "/tmp",
            .build_path = "/build",
            .install_root = "/opt/sw",
            .log_root = "/opt/logs",
        },
        .modules = .{ .init = &.{} },
    };
    scope = .{
        .site = &fallback,
        .target = &fallback.targets[0],
        .run_id = "r1",
        .log_stamp = "20260101_000000",
    };
    planner = Planner.init(scope, "lists/build.list");
    try std.testing.expectEqualStrings("/scratch/shards/r1", try planner.shardDir(arena));
    planner.scope.resume_preview = true;
    const preview_dir = try planner.shardDir(arena);
    try std.testing.expectEqualStrings("/scratch/shards/.resume-preview/r1-resume-preview", preview_dir);
    planner.scope.resume_preview = false;
    planner.scope.run_id = "r1-resume-preview";
    const live_suffixed = try planner.shardDir(arena);
    try std.testing.expectEqualStrings("/scratch/shards/r1-resume-preview", live_suffixed);
    try std.testing.expect(!std.mem.eql(u8, preview_dir, live_suffixed));
}

test "a local line carries the options of its list line and one robot path" {
    const t = std.testing;
    try t.expect(execArgsMatch(&.{}, &.{}));
    try t.expect(execArgsMatch(&.{ "--from-commit=abc", "--robot" }, &.{ "--robot", "--robot-paths=/a:/b" }));
    try t.expect(execArgsMatch(&.{ "--robot", "--from-commit", "abc" }, &.{ "--robot", "--robot-paths=/a" }));
    try t.expect(execArgsMatch(&.{"--robot"}, &.{"--robot"}));
    try t.expect(!execArgsMatch(&.{"--robot"}, &.{ "--robot", "--hooks=/h.py" }));
    try t.expect(!execArgsMatch(&.{"--robot"}, &.{ "--hooks=/h.py", "--robot", "--robot-paths=/a" }));
    try t.expect(!execArgsMatch(&.{"--robot"}, &.{ "--robot", "--robot-paths=/a", "--include-easyblocks=/x" }));
    try t.expect(!execArgsMatch(&.{ "--robot", "--rebuild" }, &.{"--robot"}));
    try t.expect(!execArgsMatch(&.{"--from-commit=abc"}, &.{"--from-commit=def"}));
}

fn isOneName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

fn parseUnitWaves(
    a: Allocator,
    plan_path: []const u8,
    unit_name: []const u8,
    value: ?std.json.Value,
    line_count: usize,
) !Result([]const []const usize) {
    const v = value orelse return .{ .ok = &.{} };
    if (v == .null) return .{ .ok = &.{} };
    if (v != .array) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves must be an array or null", .{ plan_path, unit_name })) };
    }
    if (v.array.items.len == 0) return .{ .ok = &.{} };

    var waves: std.ArrayList([]const usize) = .empty;
    const seen = try a.alloc(bool, line_count);
    @memset(seen, false);
    var seen_count: usize = 0;

    for (v.array.items, 0..) |w, wi| {
        const idx_v = if (w == .object) w.object.get("line_indices") else null;
        if (idx_v == null or idx_v.? != .array) {
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves[{d}].line_indices must be an array", .{ plan_path, unit_name, wi })) };
        }
        const indices = idx_v.?.array.items;
        if (indices.len == 0) {
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves[{d}].line_indices must not be empty", .{ plan_path, unit_name, wi })) };
        }
        var wave: std.ArrayList(usize) = .empty;
        for (indices) |raw_idx| {
            const idx_u64 = eb.jsonAsU64(raw_idx) orelse {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves[{d}].line_indices entries must be integers", .{ plan_path, unit_name, wi })) };
            };
            const idx: usize = @intCast(idx_u64);
            if (idx >= line_count) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves[{d}] index {d} out of range (len {d})", .{ plan_path, unit_name, wi, idx, line_count })) };
            }
            if (seen[idx]) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves contains duplicate line index {d}", .{ plan_path, unit_name, idx })) };
            }
            seen[idx] = true;
            seen_count += 1;
            try wave.append(a, idx);
        }
        try waves.append(a, try wave.toOwnedSlice(a));
    }
    if (seen_count != line_count) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s}.waves covers {d} of {d} line(s)", .{ plan_path, unit_name, seen_count, line_count })) };
    }
    return .{ .ok = try waves.toOwnedSlice(a) };
}

pub fn readUnits(a: Allocator, dir: []const u8) !Result([]const Unit) {
    const plan_path = try std.fs.path.join(a, &.{ dir, "plan.json" });
    const v = switch (try eb.readJsonOutput(a, plan_path, "eb-stack stack shard")) {
        .ok => |loaded| loaded.parsed.value,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    if (v != .object) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: expected JSON object", .{plan_path})) };
    }

    const checks = [_]struct { k: []const u8, is_arr: bool }{
        .{ .k = "cpu_prerequisites", .is_arr = false },
        .{ .k = "prelude", .is_arr = false },
        .{ .k = "shards", .is_arr = true },
    };
    for (checks) |ck| {
        if (v.object.get(ck.k)) |val| {
            if (val != .null) {
                const ok = if (ck.is_arr) val == .array else val == .object;
                if (!ok) {
                    const wanted: []const u8 = if (ck.is_arr) "an array" else "an object";
                    return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: {s} must be {s} or null", .{ plan_path, ck.k, wanted })) };
                }
            }
        }
    }

    // `stack shard --materialize` names the `.local.list` it wrote for
    // each unit; the build runs those. Absent or null means the verbatim list.
    const local: ?[]const []const u8 = blk: {
        const mv = v.object.get("materialized") orelse break :blk null;
        if (mv == .null) break :blk null;
        const lists_v = if (mv == .object) mv.object.get("lists") else null;
        const lists = lists_v orelse return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: materialized.lists must be an array of file names", .{plan_path})) };
        if (lists != .array) {
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: materialized.lists must be an array of file names", .{plan_path})) };
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (lists.array.items) |item| {
            if (item != .string) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: materialized.lists must be an array of file names", .{plan_path})) };
            }
            try names.append(a, item.string);
        }
        break :blk try names.toOwnedSlice(a);
    };

    var units: std.ArrayList(Unit) = .empty;
    const addUnit = struct {
        fn call(
            alloc: Allocator,
            out: *std.ArrayList(Unit),
            d: []const u8,
            pp: []const u8,
            name: []const u8,
            kind: UnitKind,
            role: resolve.Role,
            local_lists: ?[]const []const u8,
            entry: ?std.json.Value,
        ) !?Fail {
            const ev = entry orelse return null;
            if (ev != .object) return null;
            const fv = ev.object.get("file") orelse return null;
            if (fv != .string) return null;
            const file = fv.string;
            if (!isOneName(file)) {
                return Fail.failed(try std.fmt.allocPrint(alloc, "shard plan file `{s}` is not a file name in {s}", .{ file, d }));
            }
            const lp = try std.fs.path.join(alloc, &.{ d, file });
            const lst = eb.readTextFile(alloc, lp, 32 * 1024 * 1024) catch |e| {
                return Fail.failed(try std.fmt.allocPrint(alloc, "cannot read {s}: {s}", .{ lp, @errorName(e) }));
            };
            const parsed_lines = switch (try list_mod.parseList(alloc, lst)) {
                .ok => |pl| pl,
                .err => |msg| return Fail.usage(msg),
            };
            if (parsed_lines.len == 0) return null;
            const waves = switch (try parseUnitWaves(alloc, pp, name, ev.object.get("waves"), parsed_lines.len)) {
                .ok => |w| w,
                .err => |f| return f,
            };
            const fp: ?u64 = if (ev.object.get("inode_footprint")) |iv| eb.jsonAsU64(iv) else null;
            var exec_lines: ?[]const list_mod.ListLine = null;
            if (local_lists) |names| {
                const stem_file = if (std.mem.endsWith(u8, file, ".list")) file[0 .. file.len - ".list".len] else file;
                const local_name = try std.fmt.allocPrint(alloc, "{s}.local.list", .{stem_file});
                var listed = false;
                for (names) |n| if (std.mem.eql(u8, n, local_name)) {
                    listed = true;
                    break;
                };
                if (!listed) {
                    return Fail.failed(try std.fmt.allocPrint(alloc, "{s}: materialized.lists has no {s} for {s}", .{ pp, local_name, file }));
                }
                if (!isOneName(local_name)) {
                    return Fail.failed(try std.fmt.allocPrint(alloc, "shard plan file `{s}` is not a file name in {s}", .{ local_name, d }));
                }
                const lp2 = try std.fs.path.join(alloc, &.{ d, local_name });
                const lst2 = eb.readTextFile(alloc, lp2, 32 * 1024 * 1024) catch |e| {
                    return Fail.failed(try std.fmt.allocPrint(alloc, "cannot read {s}: {s}", .{ lp2, @errorName(e) }));
                };
                const exec_parsed = switch (try list_mod.parseList(alloc, lst2)) {
                    .ok => |pl| pl,
                    .err => |msg| return Fail.usage(msg),
                };
                const same = exec_parsed.len == parsed_lines.len and blk: {
                    for (exec_parsed, parsed_lines) |el, ll| {
                        if (!std.mem.eql(u8, stemOf(el.easyconfig), stemOf(ll.easyconfig))) break :blk false;
                    }
                    break :blk true;
                };
                if (!same) {
                    return Fail.failed(try std.fmt.allocPrint(alloc, "{s}: {s} does not have the lines of {s}, one easyconfig for each, in order", .{ pp, local_name, file }));
                }
                // The option policy reads the lines of `file`, and `eb` gets
                // the words of the local list, so the two carry the same
                // options.
                for (exec_parsed, parsed_lines) |el, ll| {
                    if (!execArgsMatch(ll.args, el.args)) {
                        return Fail.failed(try std.fmt.allocPrint(alloc, "{s}: line `{s}` of {s} does not carry the options of `{s}` in {s}; a local line drops --from-commit and adds one --robot-paths, and changes nothing else", .{ pp, el.raw, local_name, ll.raw, file }));
                    }
                }
                exec_lines = exec_parsed;
            }
            try out.append(alloc, .{
                .name = name,
                .kind = kind,
                .role = role,
                .lines = parsed_lines,
                .footprint = fp,
                .exec_lines = exec_lines,
                .waves = waves,
            });
            return null;
        }
    }.call;

    if (try addUnit(a, &units, dir, plan_path, "cpu-prerequisites", .cpu_prerequisites, .cpu, local, v.object.get("cpu_prerequisites"))) |f| return .{ .err = f };
    if (try addUnit(a, &units, dir, plan_path, "prelude", .prelude, .build, local, v.object.get("prelude"))) |f| return .{ .err = f };

    if (v.object.get("shards")) |sv| if (sv == .array) {
        for (sv.array.items, 0..) |s_ent, i| {
            const has_file = s_ent == .object and (if (s_ent.object.get("file")) |fv| fv == .string else false);
            if (!has_file) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: shards[{d}].file must be a string", .{ plan_path, i })) };
            }
            const name = if (s_ent.object.get("name")) |nv|
                (if (nv == .string) nv.string else try std.fmt.allocPrint(a, "shard-{d:0>2}", .{i + 1}))
            else
                try std.fmt.allocPrint(a, "shard-{d:0>2}", .{i + 1});
            if (!isOneName(name)) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: shards[{d}].name `{s}` is not one file name", .{ plan_path, i, name })) };
            }
            if (try addUnit(a, &units, dir, plan_path, name, .shard, .build, local, s_ent)) |f| return .{ .err = f };
        }
    };

    if (units.items.len == 0) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s} contains no build units", .{plan_path})) };
    }
    for (units.items, 0..) |u, i| {
        for (units.items[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, u.name)) {
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s} contains duplicate unit name `{s}`", .{ plan_path, u.name })) };
            }
        }
    }
    return .{ .ok = try units.toOwnedSlice(a) };
}

// ---------- Plan JSON serialization ----------

fn jsonIndent(out: *std.ArrayList(u8), a: Allocator, level: usize) !void {
    for (0..level * 2) |_| try out.append(a, ' ');
}

fn writeJsonStrArr(out: *std.ArrayList(u8), a: Allocator, arr: []const []const u8, level: usize) !void {
    if (arr.len == 0) {
        try out.appendSlice(a, "[]");
        return;
    }
    try out.appendSlice(a, "[\n");
    for (arr, 0..) |item, i| {
        if (i > 0) try out.appendSlice(a, ",\n");
        try jsonIndent(out, a, level + 1);
        try eb.writeJsonString(out, a, item);
    }
    try out.append(a, '\n');
    try jsonIndent(out, a, level);
    try out.append(a, ']');
}

fn writeJsonEnv(out: *std.ArrayList(u8), a: Allocator, em: *const resolve.EnvMap, level: usize) !void {
    const keys = try em.sortedKeys(a);
    if (keys.len == 0) {
        try out.appendSlice(a, "{}");
        return;
    }
    try out.appendSlice(a, "{\n");
    for (keys, 0..) |k, i| {
        if (i > 0) try out.appendSlice(a, ",\n");
        try jsonIndent(out, a, level + 1);
        try eb.writeJsonString(out, a, k);
        try out.appendSlice(a, ": ");
        try eb.writeJsonString(out, a, em.get(k).?);
    }
    try out.append(a, '\n');
    try jsonIndent(out, a, level);
    try out.append(a, '}');
}

/// Render `Plan` as pretty-printed JSON with sorted keys matching `serde_json::to_string_pretty`.
pub fn planToJson(a: Allocator, plan: *const Plan) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n");
    try out.appendSlice(a, "  \"build_type\": ");
    try eb.writeJsonString(&out, a, plan.build_type);
    if (plan.deselected.len > 0) {
        try out.appendSlice(a, ",\n  \"deselected\": [\n");
        for (plan.deselected, 0..) |d, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"easyconfig\": ");
            try eb.writeJsonString(&out, a, d.easyconfig);
            try out.appendSlice(a, ",\n      \"unit\": ");
            try eb.writeJsonString(&out, a, d.unit);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }
    if (plan.input_attestation_json) |att| {
        try out.print(a, ",\n  \"input_attestation\": {s}", .{att});
    }
    try out.appendSlice(a, ",\n  \"kind\": ");
    try eb.writeJsonString(&out, a, plan.kind);
    try out.print(a, ",\n  \"lines\": {d}", .{plan.lines});
    try out.appendSlice(a, ",\n  \"list\": ");
    try eb.writeJsonString(&out, a, plan.list);
    try out.appendSlice(a, ",\n  \"log_dir\": ");
    try eb.writeJsonString(&out, a, plan.log_dir);
    if (plan.package_plan_digest) |d| {
        try out.appendSlice(a, ",\n  \"package_plan_digest\": ");
        try eb.writeJsonString(&out, a, d);
    }
    try out.appendSlice(a, ",\n  \"phases\": [\n");
    for (plan.phases, 0..) |ph, pi| {
        if (pi > 0) try out.appendSlice(a, ",\n");
        try out.appendSlice(a, "    {\n");
        try out.appendSlice(a, "      \"commands\": ");
        if (ph.commands.len == 0) {
            try out.appendSlice(a, "[]");
        } else {
            try out.appendSlice(a, "[\n");
            for (ph.commands, 0..) |cmd, ci| {
                if (ci > 0) try out.appendSlice(a, ",\n");
                try out.appendSlice(a, "        {\n");
                try out.appendSlice(a, "          \"argv\": ");
                try writeJsonStrArr(&out, a, cmd.argv, 5);
                if (cmd.env.count() > 0) {
                    try out.appendSlice(a, ",\n          \"env\": ");
                    try writeJsonEnv(&out, a, &cmd.env, 5);
                }
                try out.appendSlice(a, ",\n          \"name\": ");
                try eb.writeJsonString(&out, a, cmd.name);
                if (cmd.note) |n| {
                    try out.appendSlice(a, ",\n          \"note\": ");
                    try eb.writeJsonString(&out, a, n);
                }
                try out.appendSlice(a, "\n        }");
            }
            try out.appendSlice(a, "\n      ]");
        }
        try out.appendSlice(a, ",\n      \"env\": ");
        try writeJsonEnv(&out, a, &ph.env, 3);
        try out.appendSlice(a, ",\n      \"name\": ");
        try eb.writeJsonString(&out, a, ph.name);
        if (ph.reason) |r| {
            try out.appendSlice(a, ",\n      \"reason\": ");
            try eb.writeJsonString(&out, a, r);
        }
        if (ph.role) |r| {
            try out.appendSlice(a, ",\n      \"role\": ");
            try eb.writeJsonString(&out, a, r);
        }
        try out.appendSlice(a, ",\n      \"status\": ");
        try eb.writeJsonString(&out, a, ph.status);
        try out.appendSlice(a, "\n    }");
    }
    try out.appendSlice(a, "\n  ]");
    try out.appendSlice(a, ",\n  \"run_id\": ");
    try eb.writeJsonString(&out, a, plan.run_id);
    try out.print(a, ",\n  \"schema_version\": {d}", .{plan.schema_version});
    if (plan.selected) |sel| {
        try out.print(a, ",\n  \"selected\": {d}", .{sel});
    }
    if (plan.selected_list) |sl| {
        try out.appendSlice(a, ",\n  \"selected_list\": ");
        try eb.writeJsonString(&out, a, sl);
    }
    try out.appendSlice(a, ",\n  \"site\": ");
    try eb.writeJsonString(&out, a, plan.site);
    try out.appendSlice(a, ",\n  \"target\": ");
    try eb.writeJsonString(&out, a, plan.target);
    try out.appendSlice(a, "\n}\n");
    return try out.toOwnedSlice(a);
}

test "withoutRobot strips bare robot and keeps robot path" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const args = [_][]const u8{ "--robot=/opt/ec", "--rebuild" };
    const out = try withoutRobot(a, &args);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("--rebuild", out[0]);
    try std.testing.expectEqualStrings("--robot-paths=/opt/ec:", out[1]);
}

test "missingRecipes parses eb --missing-modules lines" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const text = "  * Foo/1.0 (Foo-1.0.eb)\n  * Bar/2.0 (Bar-2.0-GCC.eb)\n  * Foo/1.0 (Foo-1.0.eb)\n";
    const out = try missingRecipes(a, text);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("Foo-1.0.eb", out[0]);
    try std.testing.expectEqualStrings("Bar-2.0-GCC.eb", out[1]);
}

test "a line install path replaces the software root" {
    const gpa = std.testing.allocator;
    const fallback = "/opt/site/software";
    const plain = try lineSoftwareRoot(gpa, &.{}, fallback);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(fallback, plain);

    const software = try lineSoftwareRoot(gpa, &.{ "--installpath=/opt/eb", "--installpath-software=/opt/custom/" }, fallback);
    defer gpa.free(software);
    try std.testing.expectEqualStrings("/opt/custom", software);

    const software_first = try lineSoftwareRoot(gpa, &.{ "--installpath-software=/opt/custom/", "--installpath=/opt/eb" }, fallback);
    defer gpa.free(software_first);
    try std.testing.expectEqualStrings("/opt/custom", software_first);

    const install = try lineSoftwareRoot(gpa, &.{ "--installpath", "/opt/eb/" }, fallback);
    defer gpa.free(install);
    try std.testing.expectEqualStrings("/opt/eb/software", install);
}

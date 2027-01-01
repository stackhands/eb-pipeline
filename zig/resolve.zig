//! Resolution of defaults and overrides into launch lines and environments
//! (matches `src/resolve.rs`). Job directories and modules are wrapped as
//! `eb-pipeline exec job-dir` and `eb-pipeline exec modules`, with no shell.
const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");
const tools_mod = @import("tools.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const Role = enum {
    plan,
    build,
    short,
    cpu,
    cache,

    pub const all = [_]Role{ .plan, .build, .short, .cpu, .cache };

    pub fn name(self: Role) []const u8 {
        return @tagName(self);
    }
};

fn pick(a: ?schema.PhaseArgs, role: Role) ?[]const u8 {
    const pa = a orelse return null;
    return switch (role) {
        .plan => pa.plan,
        .build => pa.build,
        .short => pa.short,
        .cpu => pa.cpu,
        .cache => pa.cache,
    };
}

pub fn roleArgs(s: *const schema.Site, t: *const schema.Target, role: Role) ?[]const u8 {
    return pick(t.phases, role) orelse pick(s.phase_defaults, role) orelse switch (role) {
        .cpu => roleArgs(s, t, .build),
        else => null,
    };
}

/// The first trimmed line of `log` in which `eb-pipeline exec job-dir` says
/// why it started no command.
pub fn jobDirRefusal(log: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (std.mem.indexOf(u8, t, "eb-pipeline: ") != null and std.mem.indexOf(u8, t, "filesystems.job_dir names") != null) {
            return t;
        }
    }
    return null;
}

/// `eb-pipeline exec modules --`.
pub fn moduleWrapper(arena: Allocator, bin: []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, bin);
    try out.append(arena, "exec");
    try out.append(arena, "modules");
    try out.append(arena, "--");
    return out.toOwnedSlice(arena);
}

/// Ordered key->value environment builder (emits sorted keys in JSON/TOML).
pub const EnvMap = struct {
    map: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    /// Stores copies of `k` and `v`. A key already present keeps its stored copy,
    /// and the value it replaces is released.
    pub fn put(self: *EnvMap, arena: Allocator, k: []const u8, v: []const u8) Allocator.Error!void {
        const key = try arena.dupe(u8, k);
        errdefer arena.free(key);
        const value = try arena.dupe(u8, v);
        errdefer arena.free(value);
        const gop = try self.map.getOrPut(arena, key);
        if (gop.found_existing) {
            arena.free(key);
            arena.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = value;
    }

    /// Releases every stored key and value and the map itself.
    pub fn deinit(self: *EnvMap, arena: Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            arena.free(e.key_ptr.*);
            arena.free(e.value_ptr.*);
        }
        self.map.deinit(arena);
        self.* = .{};
    }

    pub fn get(self: *const EnvMap, k: []const u8) ?[]const u8 {
        return self.map.get(k);
    }

    pub fn extendFromStringMap(self: *EnvMap, arena: Allocator, sm: schema.StringMap) Allocator.Error!void {
        for (sm.entries) |e| try self.put(arena, e.key, e.value);
    }

    pub fn extend(self: *EnvMap, arena: Allocator, other: *const EnvMap) Allocator.Error!void {
        var it = other.map.iterator();
        while (it.next()) |e| try self.put(arena, e.key_ptr.*, e.value_ptr.*);
    }

    pub fn count(self: *const EnvMap) usize {
        return self.map.count();
    }

    pub fn sortedKeys(self: *const EnvMap, arena: Allocator) Allocator.Error![][]const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        var it = self.map.iterator();
        while (it.next()) |e| try keys.append(arena, e.key_ptr.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        return keys.toOwnedSlice(arena);
    }
};

/// Single path component for a repository path (matches `resume::workspace_key`).
pub fn workspaceKey(arena: Allocator, repo: []const u8) Allocator.Error![]u8 {
    if (std.mem.indexOfAny(u8, repo, "_%") == null) {
        var key = try arena.alloc(u8, repo.len);
        var all_dot_under = true;
        for (repo, 0..) |c, i| {
            const ch = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') c else '_';
            key[i] = ch;
            if (ch != '_' and ch != '.') all_dot_under = false;
        }
        if (key.len == 0 or all_dot_under) return arena.dupe(u8, "repository");
        return key;
    }
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (repo) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '.') {
            try out.append(arena, b);
        } else {
            try out.append(arena, '%');
            try out.append(arena, hex[b >> 4]);
            try out.append(arena, hex[b & 0x0f]);
        }
    }
    return out.toOwnedSlice(arena);
}

pub fn licenceGroup(gpa: Allocator, l: *const schema.Licences, pkg_name: []const u8, version: ?[]const u8) Allocator.Error!?[]const u8 {
    const g = l.groups.get(pkg_name) orelse return null;
    if (l.below_version.get(pkg_name)) |limit| {
        const lim = (try tools_mod.parseVersion(gpa, limit)) orelse return null;
        defer gpa.free(lim);
        if (version) |vs| {
            if (try tools_mod.parseVersion(gpa, vs)) |v| {
                defer gpa.free(v);
                if (tools_mod.cmpVersion(v, lim) != .lt) return null;
            }
        }
    }
    return g;
}

pub const Scope = struct {
    site: *const schema.Site,
    site_file: ?[]const u8 = null,
    /// The approved bytes of `site_file` under `run --site-approvals`.
    /// The `[attest]` and `[watch]` records hash these bytes in place of reading the path.
    site_bytes: ?[]const u8 = null,
    target: *const schema.Target,
    build_type: ?[]const u8 = null,
    run_id: []const u8,
    log_stamp: []const u8,
    resume_preview: bool = false,
    /// Executable name/path used for `eb-pipeline exec ...` wrappers.
    /// Defaults to `"eb-pipeline"` for deterministic plan output; `run` can
    /// pass the resolved `/proc/self/exe` path.
    self_bin: []const u8 = "eb-pipeline",
    /// Only the live runner adds an in-allocation status handshake.
    report_worker: bool = false,

    pub fn buildName(self: *const Scope) []const u8 {
        return self.build_type orelse "default";
    }

    pub fn logDir(self: *const Scope, arena: Allocator) Allocator.Error![]u8 {
        const root = std.mem.trimEnd(u8, self.site.filesystems.log_root, "/");
        if (self.resume_preview) {
            return std.fmt.allocPrint(arena, "{s}/{s}-resume-preview/{s}", .{ root, self.log_stamp, self.target.name });
        }
        return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ root, self.log_stamp, self.target.name });
    }

    pub fn installPrefix(self: *const Scope) []const u8 {
        return self.target.site_prefix orelse self.site.filesystems.install_root;
    }

    pub fn softwareRoot(self: *const Scope, arena: Allocator) Allocator.Error![]u8 {
        if (self.target.software_root) |sr| return arena.dupe(u8, sr);
        return std.fmt.allocPrint(arena, "{s}/software", .{self.installPrefix()});
    }

    pub fn modulesRoot(self: *const Scope, arena: Allocator) Allocator.Error![]u8 {
        if (self.target.modules_root) |mr| return arena.dupe(u8, mr);
        return std.fmt.allocPrint(arena, "{s}/modules", .{self.installPrefix()});
    }

    pub fn ledgerConfig(self: *const Scope) ?[]const u8 {
        if (self.target.ledger_config) |lc| return lc;
        if (self.site.rebuild) |r| return r.ledger_config;
        return null;
    }

    pub fn perTarget(self: *const Scope, arena: Allocator, path: []const u8) Allocator.Error![]u8 {
        return native_exec.replaceAll(arena, path, "{target}", self.target.name);
    }

    pub fn buildPath(self: *const Scope, arena: Allocator) Allocator.Error![]u8 {
        return self.perTarget(arena, self.site.filesystems.build_path);
    }

    pub fn sourcePaths(self: *const Scope, arena: Allocator) Allocator.Error![][]u8 {
        const paths = self.site.filesystems.source_paths;
        var out: std.ArrayList([]u8) = .empty;
        var directory: ?[]u8 = null;
        for (paths) |p| {
            if (std.mem.indexOf(u8, p, "{run_id}") == null) {
                try out.append(arena, try self.perTarget(arena, p));
                continue;
            }
            // A stack file check has no run. Only the static caches exist then.
            if (self.run_id.len == 0) continue;
            // A colon separates EasyBuild search paths. Tilde cannot occur in
            // a run id, so this substitution preserves distinct directories.
            if (directory == null) directory = try native_exec.replaceAll(arena, self.run_id, ":", "~");
            const expanded = try self.perTarget(arena, p);
            try out.append(arena, try native_exec.replaceAll(arena, expanded, "{run_id}", directory.?));
        }
        return out.toOwnedSlice(arena);
    }

    pub fn stateRoot(self: *const Scope, arena: Allocator) Allocator.Error!?[]u8 {
        const r = self.site.rebuild orelse return null;
        const sr = r.state_root orelse return null;
        return try self.perTarget(arena, sr);
    }

    pub fn watchStateDir(self: *const Scope, arena: Allocator) Allocator.Error!?[]u8 {
        const w = self.site.watchOn() orelse return null;
        if (w.state_dir) |d| return try self.perTarget(arena, d);
        const prefix = std.mem.trimEnd(u8, self.installPrefix(), "/");
        return try std.fmt.allocPrint(arena, "{s}/.eb-pipeline-watch", .{prefix});
    }

    pub fn eessiInstallNote(self: *const Scope, arena: Allocator) Allocator.Error!?[]u8 {
        const es = self.site.eessiOn() orelse return null;
        if (!es.site_install or std.mem.eql(u8, self.site.filesystems.export_install_vars, "split")) return null;
        const base = try std.fmt.allocPrint(arena, "{s}/versions", .{std.mem.trimEnd(u8, self.installPrefix(), "/")});
        const cpu = self.target.cpu_target orelse "<cpu subdir>";
        const accel = if (self.target.accel_target) |a|
            (if (a.len > 0)
                try std.fmt.allocPrint(arena, ", plus `/{s}` for an NVIDIA target when EESSI_ACCELERATOR_INSTALL is set", .{a})
            else
                "")
        else
            "";
        return try std.fmt.allocPrint(arena, "EESSI-extend replaces EASYBUILD_INSTALLPATH when it loads: {s}/<release>/software/linux/{s}{s}", .{ base, cpu, accel });
    }

    fn typeOverride(self: *const Scope) ?*const schema.BuildTypeOverride {
        const bt = self.build_type orelse return null;
        return self.target.build_types.get(bt);
    }

    pub fn optarch(self: *const Scope) ?[]const u8 {
        if (self.typeOverride()) |o| if (o.eb_optarch) |v| return v;
        return self.target.eb_optarch;
    }

    pub fn maxParallel(self: *const Scope) ?u32 {
        if (self.typeOverride()) |o| if (o.max_parallel) |v| return v;
        return self.target.max_parallel;
    }

    pub fn jobName(self: *const Scope, arena: Allocator, phase: []const u8) Allocator.Error![]u8 {
        const a = try native_exec.replaceAll(arena, self.site.scheduler.job_name_template, "{project}", self.site.project());
        const b = try native_exec.replaceAll(arena, a, "{build}", self.buildName());
        const c = try native_exec.replaceAll(arena, b, "{phase}", phase);
        return native_exec.replaceAll(arena, c, "{target}", self.target.name);
    }

    /// `eb-pipeline exec job-dir [--resume] --`.
    pub fn jobDirWrap(self: *const Scope, arena: Allocator) Allocator.Error![][]const u8 {
        if (self.site.filesystems.job_dir == null) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(arena, self.self_bin);
        try out.append(arena, "exec");
        try out.append(arena, "job-dir");
        if (self.site.resumeOn() != null) try out.append(arena, "--resume");
        try out.append(arena, "--");
        return out.toOwnedSlice(arena);
    }

    pub fn jobWrap(self: *const Scope, arena: Allocator) Allocator.Error![][]const u8 {
        return self.jobDirWrap(arena);
    }

    /// `eb-pipeline exec modules --`, which loads modules through Lmod on the node.
    pub fn moduleWrap(self: *const Scope, arena: Allocator) Allocator.Error![][]const u8 {
        const m = &self.site.modules;
        if (m.init.len == 0 and !m.unuse_path) return &.{};
        return moduleWrapper(arena, self.self_bin);
    }

    pub fn moduleWrapAlways(self: *const Scope, arena: Allocator) Allocator.Error![][]const u8 {
        return moduleWrapper(arena, self.self_bin);
    }

    /// CPU binds the build route when that phase is listed (what `explain` prints).
    /// A cpu-only route keeps phase `cpu` so the prefix still applies.
    fn routePhase(self: *const Scope, phase: []const u8) []const u8 {
        if (std.mem.eql(u8, phase, "cpu") and self.activeRoute("build") != null) return "build";
        return phase;
    }

    fn activeRoute(self: *const Scope, phase: []const u8) ?*const schema.Route {
        const r = &(self.target.route orelse return null);
        if (!std.mem.eql(u8, r.kind, "command")) return null;
        for (r.phases) |p| if (std.mem.eql(u8, p, phase)) return r;
        return null;
    }

    fn renderBasic(self: *const Scope, arena: Allocator, t: []const u8, phase: []const u8) Allocator.Error![]u8 {
        const ld = try self.logDir(arena);
        const pd = try std.fmt.allocPrint(arena, "{s}/{s}", .{ ld, phase });
        const wd = try self.buildPath(arena);
        const a = try native_exec.replaceAll(arena, t, "{phase_dir}", pd);
        const b = try native_exec.replaceAll(arena, a, "{log_dir}", ld);
        const c = try native_exec.replaceAll(arena, b, "{work_dir}", wd);
        const d = try native_exec.replaceAll(arena, c, "{target}", self.target.name);
        return native_exec.replaceAll(arena, d, "{phase}", phase);
    }

    fn renderShares(self: *const Scope, arena: Allocator, l: []const []const u8, phase: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (l, 0..) |s, idx| {
            if (idx > 0) try out.append(arena, ':');
            try out.appendSlice(arena, try self.renderBasic(arena, s, phase));
        }
        return out.toOwnedSlice(arena);
    }

    fn renderRoute(self: *const Scope, arena: Allocator, r: *const schema.Route, t: []const u8, phase: []const u8) Allocator.Error![]u8 {
        const basic = try self.renderBasic(arena, t, phase);
        const ro = try self.renderShares(arena, r.shares_ro, phase);
        const rw = try self.renderShares(arena, r.shares_rw, phase);
        const a = try native_exec.replaceAll(arena, basic, "{runtime_root}", r.runtime_root orelse "");
        const b = try native_exec.replaceAll(arena, a, "{shares_ro}", ro);
        return native_exec.replaceAll(arena, b, "{shares_rw}", rw);
    }

    pub const LaunchResult = union(enum) {
        ok: [][]const u8,
        err: []u8,
    };

    pub fn launch(self: *const Scope, arena: Allocator, role: Role, phase: []const u8) Allocator.Error!LaunchResult {
        return self.launchWith(arena, role, phase, null);
    }

    pub fn launchWith(self: *const Scope, arena: Allocator, role: Role, phase: []const u8, args: ?[]const u8) Allocator.Error!LaunchResult {
        return self.launchRouted(arena, role, phase, args, if (role == .cpu) self.routePhase(role.name()) else null);
    }

    pub fn launchRouted(self: *const Scope, arena: Allocator, role: Role, phase: []const u8, args: ?[]const u8, route_phase: ?[]const u8) Allocator.Error!LaunchResult {
        var out: std.ArrayList([]const u8) = .empty;
        if (route_phase) |rp| {
            if (self.activeRoute(rp)) |r| {
                const cmd_str = r.command orelse "";
                switch (try list_mod.splitArgs(arena, cmd_str)) {
                    .err => |m| return .{ .err = m },
                    .ok => |parts| for (parts) |p| try out.append(arena, p),
                }
                if (r.args.len > 0) {
                    for (r.args) |a| try out.append(arena, try self.renderRoute(arena, r, a, rp));
                    try out.append(arena, "--");
                }
            }
        }
        if (std.mem.eql(u8, self.site.scheduler.kind, "slurm")) {
            switch (try list_mod.splitArgs(arena, self.site.scheduler.launch)) {
                .err => |m| return .{ .err = m },
                .ok => |parts| for (parts) |p| try out.append(arena, p),
            }
            for (self.site.scheduler.common_args) |ca| try out.append(arena, ca);
            const jn = try self.jobName(arena, phase);
            try out.append(arena, try std.fmt.allocPrint(arena, "--job-name={s}", .{jn}));
            const ra = args orelse roleArgs(self.site, self.target, role);
            if (ra) |a| {
                switch (try list_mod.splitArgs(arena, a)) {
                    .err => |m| return .{ .err = m },
                    .ok => |parts| for (parts) |p| try out.append(arena, p),
                }
            }
            if (self.report_worker) {
                try out.appendSlice(arena, &.{ self.self_bin, "__worker-status", "--" });
            }
            const jw = try self.jobWrap(arena);
            try out.appendSlice(arena, jw);
        }
        return .{ .ok = try out.toOwnedSlice(arena) };
    }

    pub fn routeEnv(self: *const Scope, arena: Allocator, phase: []const u8, digest: ?[]const u8) Allocator.Error!EnvMap {
        var e: EnvMap = .{};
        const rp = self.routePhase(phase);
        const r = self.activeRoute(rp) orelse return e;
        for (r.env.entries) |ev| {
            try e.put(arena, ev.key, try self.renderRoute(arena, r, ev.value, rp));
        }
        if (r.runtime_root) |root| try e.put(arena, "EB_PIPELINE_ROUTE_RUNTIME_ROOT", root);
        if (r.shares_ro.len > 0) try e.put(arena, "EB_PIPELINE_ROUTE_SHARES_RO", try self.renderShares(arena, r.shares_ro, rp));
        if (r.shares_rw.len > 0) try e.put(arena, "EB_PIPELINE_ROUTE_SHARES_RW", try self.renderShares(arena, r.shares_rw, rp));
        if (r.receipt_digest_env) |n| {
            const v = digest orelse try std.fmt.allocPrint(arena, "${{{s}}}", .{n});
            try e.put(arena, "EB_PIPELINE_ROUTE_RECEIPT_DIGEST", v);
        }
        return e;
    }

    pub fn routeDirs(self: *const Scope, arena: Allocator, phase: []const u8) Allocator.Error![][]u8 {
        const rp = self.routePhase(phase);
        const r = self.activeRoute(rp) orelse return &.{};
        var uses = false;
        for (r.args) |a| if (std.mem.indexOf(u8, a, "{phase_dir}") != null) {
            uses = true;
        };
        for (r.shares_ro) |a| if (std.mem.indexOf(u8, a, "{phase_dir}") != null) {
            uses = true;
        };
        for (r.shares_rw) |a| if (std.mem.indexOf(u8, a, "{phase_dir}") != null) {
            uses = true;
        };
        for (r.env.entries) |ev| if (std.mem.indexOf(u8, ev.value, "{phase_dir}") != null) {
            uses = true;
        };
        if (!uses) return &.{};
        const dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ try self.logDir(arena), rp });
        const out = try arena.alloc([]u8, 1);
        out[0] = dir;
        return out;
    }

    pub fn hardwareEnv(self: *const Scope, arena: Allocator, role: Role) Allocator.Error!EnvMap {
        var e: EnvMap = .{};
        const cpu = &(self.target.cpu_hardware orelse return e);
        const hw: ?*const schema.Hardware = if (role == .cpu) cpu else if (self.target.hardware) |*h| h else null;
        if (hw) |h| {
            if (h.vendor_id) |v| try e.put(arena, "EB_PIPELINE_HW_VENDOR_ID", v);
            if (h.cpu_family) |v| try e.put(arena, "EB_PIPELINE_HW_CPU_FAMILY", try std.fmt.allocPrint(arena, "{d}", .{v}));
            if (h.model) |v| try e.put(arena, "EB_PIPELINE_HW_MODEL", try std.fmt.allocPrint(arena, "{d}", .{v}));
        }
        return e;
    }

    pub fn fetchEnv(self: *const Scope, arena: Allocator) Allocator.Error!EnvMap {
        var e: EnvMap = .{};
        if (self.target.fetch_profile_json) |j| {
            try e.put(arena, "EB_PIPELINE_FETCH_PROFILE", j);
        }
        return e;
    }

    pub fn env(self: *const Scope, arena: Allocator) Allocator.Error!EnvMap {
        const s = self.site;
        var e: EnvMap = .{};
        try e.extendFromStringMap(arena, s.scheduler.env);

        const fs = &s.filesystems;
        try e.put(arena, "EASYBUILD_TMPDIR", fs.tmp);
        try e.put(arena, "EASYBUILD_BUILDPATH", try self.buildPath(arena));
        if (fs.job_dir) |j| try e.put(arena, "EB_PIPELINE_JOB_DIR", j);
        if (s.resumeOn() != null and fs.job_dir != null) {
            if (fs.configs_repo) |repo| {
                try e.put(arena, "EB_PIPELINE_WORKSPACE_REPO", try workspaceKey(arena, repo));
            }
        }
        if (fs.source_paths.len > 0) {
            const sp = try self.sourcePaths(arena);
            var joined: std.ArrayList(u8) = .empty;
            for (sp, 0..) |p, idx| {
                if (idx > 0) try joined.append(arena, ':');
                try joined.appendSlice(arena, p);
            }
            const paths = try joined.toOwnedSlice(arena);
            try e.put(arena, "EASYBUILD_SOURCEPATH", paths);
            try e.put(arena, "EASYBUILD_SOURCEPATH_DATA", paths);
        }
        if (std.mem.eql(u8, fs.export_install_vars, "split")) {
            try e.put(arena, "EASYBUILD_INSTALLPATH_SOFTWARE", try self.softwareRoot(arena));
            try e.put(arena, "EASYBUILD_INSTALLPATH_MODULES", try self.modulesRoot(arena));
        } else {
            try e.put(arena, "EASYBUILD_INSTALLPATH", self.installPrefix());
        }
        if (self.optarch()) |o| try e.put(arena, "EASYBUILD_OPTARCH", o);
        if (self.maxParallel()) |p| try e.put(arena, "EASYBUILD_MAX_PARALLEL", try std.fmt.allocPrint(arena, "{d}", .{p}));
        if (self.target.cuda_compute_capabilities) |c| try e.put(arena, "EASYBUILD_CUDA_COMPUTE_CAPABILITIES", c);
        if (fs.read_only_installdir) try e.put(arena, "EASYBUILD_READ_ONLY_INSTALLDIR", fs.read_only_installdir_value);
        if (fs.configs_repo) |c| try e.put(arena, "EB_PIPELINE_CONFIGS_REPO", c);
        if (self.site_file) |f| try e.put(arena, "EB_PIPELINE_SITE", f);

        try e.put(arena, "EB_PIPELINE_SITE_NAME", s.site.name);
        try e.put(arena, "EB_PIPELINE_TARGET", self.target.name);
        try e.put(arena, "EB_PIPELINE_BUILD_TYPE", self.buildName());
        try e.put(arena, "EB_PIPELINE_RUN_ID", self.run_id);
        try e.put(arena, "EB_PIPELINE_LOG_STAMP", self.log_stamp);
        try e.put(arena, "EB_PIPELINE_LOG_DIR", try self.logDir(arena));
        if (s.site.build_account) |a| try e.put(arena, "EB_PIPELINE_BUILD_ACCOUNT", a);
        if (s.site.default_group) |g| try e.put(arena, "EB_PIPELINE_DEFAULT_GROUP", g);

        if (s.modules.init.len > 0) {
            var joined: std.ArrayList(u8) = .empty;
            for (s.modules.init, 0..) |m, idx| {
                if (idx > 0) try joined.append(arena, ' ');
                try joined.appendSlice(arena, m);
            }
            try e.put(arena, "EB_PIPELINE_MODULES", try joined.toOwnedSlice(arena));
        }
        if (s.modules.unuse_path) try e.put(arena, "EB_PIPELINE_UNUSE_PATH", "1");
        if (s.modules.lmod_cmd) |c| try e.put(arena, "EB_PIPELINE_LMOD_CMD", c);

        if (s.eessiOn()) |es| {
            if (es.site_install) try e.put(arena, "EESSI_SITE_INSTALL", "1");
            if (es.bootstrap_modulepath) |b| try e.put(arena, "EESSI_SITE_BOOTSTRAP_MODULEPATH", b);
            if (self.target.cpu_target) |c| try e.put(arena, es.cpu_override_var, c);
            if (self.target.accel_target) |a| {
                try e.put(arena, es.accel_override_var, a);
                if (a.len > 0 and es.accel_match == null) {
                    try e.put(arena, "EESSI_ACCELERATOR_INSTALL", "1");
                }
            }
            try e.put(arena, "EESSI_SITE_SOFTWARE_PREFIX", self.installPrefix());
        }
        return e;
    }

    pub fn eessiUnsetEnv(self: *const Scope, arena: Allocator) Allocator.Error![][]const u8 {
        const es = self.site.eessiOn() orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        const base = [_][]const u8{
            "EESSI_CVMFS_INSTALL",
            "EESSI_SITE_INSTALL",
            "EESSI_PROJECT_INSTALL",
            "EESSI_USER_INSTALL",
            "EESSI_ACCELERATOR_INSTALL",
            "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
            "EESSI_ACCELERATOR_TARGET_OVERRIDE",
            es.cpu_override_var,
            es.accel_override_var,
        };
        for (base) |k| try out.append(arena, k);
        return out.toOwnedSlice(arena);
    }

    pub fn accelLine(self: *const Scope, easyconfig: []const u8) bool {
        const es = self.site.eessiOn() orelse return false;
        const m = es.accel_match orelse return false;
        const a = self.target.accel_target orelse return false;
        if (a.len == 0) return false;
        const base = if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |idx| easyconfig[idx + 1 ..] else easyconfig;
        return std.mem.indexOf(u8, base, m) != null;
    }

    pub fn lineEnv(self: *const Scope, arena: Allocator, easyconfig: []const u8) Allocator.Error!EnvMap {
        const pkg = try eb.packageOf(arena, easyconfig);
        var e: EnvMap = .{};
        if (self.site.modules.package_env.get(pkg.name)) |sm| try e.extendFromStringMap(arena, sm);
        if (self.target.package_env.get(pkg.name)) |sm| try e.extendFromStringMap(arena, sm);
        if (self.accelLine(easyconfig)) try e.put(arena, "EESSI_ACCELERATOR_INSTALL", "1");
        if (self.site.licencesOn()) |l| {
            if (l.env.get(pkg.name)) |sm| try e.extendFromStringMap(arena, sm);
            if (try licenceGroup(arena, l, pkg.name, pkg.version)) |g| {
                try e.put(arena, "EB_PIPELINE_LICENCE_GROUP", g);
            }
        }
        return e;
    }
};

// ---------- Explain Rendering (JSON & TOML) ----------

fn jsonIndent(out: *std.ArrayList(u8), gpa: Allocator, level: usize) Allocator.Error!void {
    for (0..level * 2) |_| try out.append(gpa, ' ');
}

fn writeJsonStrArray(out: *std.ArrayList(u8), gpa: Allocator, items: []const []const u8, indent: usize) Allocator.Error!void {
    if (items.len == 0) {
        try out.appendSlice(gpa, "[]");
        return;
    }
    try out.appendSlice(gpa, "[\n");
    for (items, 0..) |item, idx| {
        if (idx > 0) try out.appendSlice(gpa, ",\n");
        try jsonIndent(out, gpa, indent + 1);
        try eb.writeJsonString(out, gpa, item);
    }
    try out.append(gpa, '\n');
    try jsonIndent(out, gpa, indent);
    try out.append(gpa, ']');
}

fn writeJsonEnvMap(out: *std.ArrayList(u8), arena: Allocator, em: *const EnvMap, indent: usize) Allocator.Error!void {
    const keys = try em.sortedKeys(arena);
    if (keys.len == 0) {
        try out.appendSlice(arena, "{}");
        return;
    }
    try out.appendSlice(arena, "{\n");
    for (keys, 0..) |k, idx| {
        if (idx > 0) try out.appendSlice(arena, ",\n");
        try jsonIndent(out, arena, indent + 1);
        try eb.writeJsonString(out, arena, k);
        try out.appendSlice(arena, ": ");
        try eb.writeJsonString(out, arena, em.get(k).?);
    }
    try out.append(arena, '\n');
    try jsonIndent(out, arena, indent);
    try out.append(arena, '}');
}

pub const ExplainResult = union(enum) {
    ok: []u8,
    err: []u8,
};

/// Render `eb-pipeline explain` in JSON (pretty-printed, nulls stripped).
pub fn explainJson(
    arena: Allocator,
    s: *const schema.Site,
    site_file: ?[]const u8,
    target_name: ?[]const u8,
    build_type: ?[]const u8,
    self_bin: []const u8,
) Allocator.Error!ExplainResult {
    var selected: std.ArrayList(*const schema.Target) = .empty;
    if (target_name) |tn| {
        switch (try s.targetOrErr(arena, tn)) {
            .ok => |t| try selected.append(arena, t),
            .err => |m| return .{ .err = m },
        }
    } else {
        for (s.targets) |*t| try selected.append(arena, t);
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\n");
    if (build_type) |bt| {
        try out.appendSlice(arena, "  \"build_type\": ");
        try eb.writeJsonString(&out, arena, bt);
        try out.appendSlice(arena, ",\n");
    }
    try out.appendSlice(arena, "  \"scheduler\": {\n");
    try out.appendSlice(arena, "    \"common_args\": ");
    try writeJsonStrArray(&out, arena, s.scheduler.common_args, 2);
    try out.appendSlice(arena, ",\n    \"job_name_template\": ");
    try eb.writeJsonString(&out, arena, s.scheduler.job_name_template);
    try out.appendSlice(arena, ",\n    \"kind\": ");
    try eb.writeJsonString(&out, arena, s.scheduler.kind);
    try out.appendSlice(arena, ",\n    \"launch\": ");
    try eb.writeJsonString(&out, arena, s.scheduler.launch);
    try out.appendSlice(arena, "\n  },\n");

    try out.appendSlice(arena, "  \"site\": {\n");
    try out.appendSlice(arena, "    \"name\": ");
    try eb.writeJsonString(&out, arena, s.site.name);
    try out.appendSlice(arena, ",\n    \"project\": ");
    try eb.writeJsonString(&out, arena, s.project());
    try out.appendSlice(arena, "\n  },\n");

    try out.appendSlice(arena, "  \"targets\": [");
    if (selected.items.len > 0) try out.append(arena, '\n');
    for (selected.items, 0..) |t, ti| {
        if (ti > 0) try out.appendSlice(arena, ",\n");
        const scope = Scope{
            .site = s,
            .site_file = site_file,
            .target = t,
            .build_type = build_type,
            .run_id = "<run-id>",
            .log_stamp = "<log-stamp>",
            .self_bin = self_bin,
        };
        const env_map = try scope.env(arena);
        try out.appendSlice(arena, "    {\n");
        var first = true;
        const comma = struct {
            fn put(b: *std.ArrayList(u8), a: Allocator, f: *bool) Allocator.Error!void {
                if (!f.*) try b.appendSlice(a, ",\n");
                f.* = false;
            }
        }.put;

        if (t.accel_target) |v| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"accel_target\": ");
            try eb.writeJsonString(&out, arena, v);
        }
        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"build_lists\": ");
        try writeJsonStrArray(&out, arena, t.build_lists, 3);
        if (t.cpu_target) |v| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"cpu_target\": ");
            try eb.writeJsonString(&out, arena, v);
        }
        if (t.cuda_compute_capabilities) |v| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"cuda_compute_capabilities\": ");
            try eb.writeJsonString(&out, arena, v);
        }
        try comma(&out, arena, &first);
        try out.print(arena, "      \"default\": {s}", .{if (t.default) "true" else "false"});
        if (scope.optarch()) |v| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"eb_optarch\": ");
            try eb.writeJsonString(&out, arena, v);
        }
        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"env\": ");
        try writeJsonEnvMap(&out, arena, &env_map, 3);
        if (t.fetch_profile_json) |fpj| {
            try comma(&out, arena, &first);
            try out.print(arena, "      \"fetch_profile\": {s}", .{fpj});
        }
        if (try scope.eessiInstallNote(arena)) |note| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"install_note\": ");
            try eb.writeJsonString(&out, arena, note);
        }
        if (scope.ledgerConfig()) |lc| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"ledger_config\": ");
            try eb.writeJsonString(&out, arena, lc);
        }
        if (scope.maxParallel()) |mp| {
            try comma(&out, arena, &first);
            try out.print(arena, "      \"max_parallel\": {d}", .{mp});
        }
        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"modules_root\": ");
        try eb.writeJsonString(&out, arena, try scope.modulesRoot(arena));
        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"name\": ");
        try eb.writeJsonString(&out, arena, t.name);

        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"phases\": {\n");
        const ordered_roles = [_]Role{ .build, .cache, .cpu, .plan, .short };
        for (ordered_roles, 0..) |role, ri| {
            if (ri > 0) try out.appendSlice(arena, ",\n");
            const lr = try scope.launchRouted(arena, role, role.name(), null, if (role == .cpu) scope.routePhase(role.name()) else null);
            const launch_argv = switch (lr) {
                .ok => |a| a,
                .err => |m| return .{ .err = m },
            };
            try out.print(arena, "        \"{s}\": {{\n", .{role.name()});
            if (roleArgs(s, t, role)) |ra| {
                try out.appendSlice(arena, "          \"args\": ");
                try eb.writeJsonString(&out, arena, ra);
                try out.appendSlice(arena, ",\n");
            }
            try out.appendSlice(arena, "          \"launch\": ");
            try writeJsonStrArray(&out, arena, launch_argv, 5);
            try out.appendSlice(arena, "\n        }");
        }
        try out.appendSlice(arena, "\n      }");

        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"site_prefix\": ");
        try eb.writeJsonString(&out, arena, scope.installPrefix());
        try comma(&out, arena, &first);
        try out.appendSlice(arena, "      \"software_root\": ");
        try eb.writeJsonString(&out, arena, try scope.softwareRoot(arena));
        if (t.staged) |st| {
            try comma(&out, arena, &first);
            try out.print(arena, "      \"staged\": {s}", .{if (st) "true" else "false"});
        }
        if (try scope.stateRoot(arena)) |sr| {
            try comma(&out, arena, &first);
            try out.appendSlice(arena, "      \"state_root\": ");
            try eb.writeJsonString(&out, arena, sr);
        }
        try out.appendSlice(arena, "\n    }");
    }
    if (selected.items.len > 0) try out.appendSlice(arena, "\n  ");
    try out.appendSlice(arena, "]\n}\n");
    return .{ .ok = try out.toOwnedSlice(arena) };
}

fn writeTomlKey(out: *std.ArrayList(u8), a: Allocator, k: []const u8) Allocator.Error!void {
    var bare = k.len > 0;
    for (k) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) {
            bare = false;
            break;
        }
    }
    if (bare) {
        try out.appendSlice(a, k);
    } else {
        try eb.writeJsonString(out, a, k);
    }
}

fn writeTomlScalar(out: *std.ArrayList(u8), a: Allocator, v: std.json.Value) Allocator.Error!void {
    switch (v) {
        .string => |s| try eb.writeJsonString(out, a, s),
        .integer => |n| try out.print(a, "{d}", .{n}),
        .float => |f| try out.print(a, "{d}", .{f}),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .array => |arr| {
            if (arr.items.len == 0) {
                try out.appendSlice(a, "[]");
                return;
            }
            try out.appendSlice(a, "[\n");
            for (arr.items) |elem| {
                try out.appendSlice(a, "    ");
                try writeTomlScalar(out, a, elem);
                try out.appendSlice(a, ",\n");
            }
            try out.append(a, ']');
        },
        else => try out.appendSlice(a, "\"\""),
    }
}

fn isArrayOfTables(v: std.json.Value) bool {
    if (v != .array or v.array.items.len == 0) return false;
    for (v.array.items) |it| {
        if (it != .object) return false;
    }
    return true;
}

fn writeTomlTable(out: *std.ArrayList(u8), a: Allocator, prefix: []const []const u8, obj: std.json.ObjectMap) Allocator.Error!void {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = obj.iterator();
    while (it.next()) |e| try keys.append(a, e.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);

    // 1. Scalars and non-table arrays
    for (keys.items) |k| {
        const v = obj.get(k).?;
        if (v == .null or v == .object or isArrayOfTables(v)) continue;
        try writeTomlKey(out, a, k);
        try out.appendSlice(a, " = ");
        try writeTomlScalar(out, a, v);
        try out.append(a, '\n');
    }

    // 2. Sub-tables
    for (keys.items) |k| {
        const v = obj.get(k).?;
        if (v != .object) continue;
        var sub_prefix: std.ArrayList([]const u8) = .empty;
        try sub_prefix.appendSlice(a, prefix);
        try sub_prefix.append(a, k);
        if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') try out.append(a, '\n');
        try out.append(a, '[');
        for (sub_prefix.items, 0..) |seg, i| {
            if (i > 0) try out.append(a, '.');
            try writeTomlKey(out, a, seg);
        }
        try out.appendSlice(a, "]\n");
        try writeTomlTable(out, a, sub_prefix.items, v.object);
    }

    // 3. Array of tables
    for (keys.items) |k| {
        const v = obj.get(k).?;
        if (!isArrayOfTables(v)) continue;
        var sub_prefix: std.ArrayList([]const u8) = .empty;
        try sub_prefix.appendSlice(a, prefix);
        try sub_prefix.append(a, k);
        for (v.array.items) |elem| {
            if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') try out.append(a, '\n');
            try out.appendSlice(a, "[[");
            for (sub_prefix.items, 0..) |seg, i| {
                if (i > 0) try out.append(a, '.');
                try writeTomlKey(out, a, seg);
            }
            try out.appendSlice(a, "]]\n");
            try writeTomlTable(out, a, sub_prefix.items, elem.object);
        }
    }
}

/// Render `eb-pipeline explain` in TOML.
pub fn explainToml(
    arena: Allocator,
    s: *const schema.Site,
    site_file: ?[]const u8,
    target_name: ?[]const u8,
    build_type: ?[]const u8,
    self_bin: []const u8,
) Allocator.Error!ExplainResult {
    const j = switch (try explainJson(arena, s, site_file, target_name, build_type, self_bin)) {
        .ok => |text| text,
        .err => |m| return .{ .err = m },
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, j, .{}) catch {
        return .{ .err = try arena.dupe(u8, "cannot render TOML") };
    };
    var out: std.ArrayList(u8) = .empty;
    try writeTomlTable(&out, arena, &.{}, parsed.object);
    return .{ .ok = try out.toOwnedSlice(arena) };
}

test "Scope.logDir keeps a resume preview beside the run log directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = schema.Target{ .name = "cpu" };
    const targets = [_]schema.Target{target};
    const s = schema.Site{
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
            .log_root = "/opt/logs/",
        },
        .modules = .{ .init = &.{} },
    };
    var scope = Scope{
        .site = &s,
        .target = &s.targets[0],
        .run_id = "r1",
        .log_stamp = "20260101_000000",
    };
    try std.testing.expectEqualStrings("/opt/logs/20260101_000000/cpu", try scope.logDir(arena));
    scope.resume_preview = true;
    try std.testing.expectEqualStrings("/opt/logs/20260101_000000-resume-preview/cpu", try scope.logDir(arena));
}

test "Scope.moduleWrap and jobWrap emit native Zig subcommands with zero bash -c" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const mods = [_][]const u8{"EESSI/2026.06"};
    const target = schema.Target{ .name = "cpu" };
    const targets = [_]schema.Target{target};
    const s = schema.Site{
        .schema_version = 1,
        .kind = "site",
        .site = .{ .name = "t" },
        .scheduler = .{ .kind = "slurm" },
        .targets = &targets,
        .filesystems = .{
            .scratch = "/scratch",
            .tmp = "{job_dir}/tmp",
            .build_path = "{job_dir}/build/{target}",
            .job_dir = "/local/{user}.{job}",
            .install_root = "/opt/sw",
            .log_root = "/opt/logs",
        },
        .modules = .{ .init = &mods },
    };
    const scope = Scope{
        .site = &s,
        .target = &s.targets[0],
        .run_id = "r1",
        .log_stamp = "20260101_000000",
    };

    const jw = try scope.jobDirWrap(arena);
    try std.testing.expectEqual(@as(usize, 4), jw.len);
    try std.testing.expectEqualStrings("eb-pipeline", jw[0]);
    try std.testing.expectEqualStrings("exec", jw[1]);
    try std.testing.expectEqualStrings("job-dir", jw[2]);
    try std.testing.expectEqualStrings("--", jw[3]);

    const mw = try scope.moduleWrap(arena);
    try std.testing.expectEqual(@as(usize, 4), mw.len);
    try std.testing.expectEqualStrings("eb-pipeline", mw[0]);
    try std.testing.expectEqualStrings("exec", mw[1]);
    try std.testing.expectEqualStrings("modules", mw[2]);
    try std.testing.expectEqualStrings("--", mw[3]);

    const log = "srun: error\n  eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, which filesystems.job_dir names \r\n";
    try std.testing.expectEqualStrings(
        "eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, which filesystems.job_dir names",
        jobDirRefusal(log).?,
    );
    try std.testing.expect(jobDirRefusal("srun: error: node01\n") == null);
}

test "EnvMap.put releases the copies a duplicate key replaces" {
    const gpa = std.testing.allocator;
    var env: EnvMap = .{};
    defer env.deinit(gpa);
    try env.put(gpa, "A", "1");
    try env.put(gpa, "B", "3");
    try env.put(gpa, "A", "2");
    try std.testing.expectEqual(@as(usize, 2), env.count());
    try std.testing.expectEqualStrings("2", env.get("A").?);
    try std.testing.expectEqualStrings("3", env.get("B").?);
    try env.put(gpa, "A", env.get("A").?);
    try std.testing.expectEqualStrings("2", env.get("A").?);
}

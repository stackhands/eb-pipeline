//! `eb-pipeline exec`: decisions made on the node that runs a step, then
//! `execve` of the wrapped command. No shell runs between them.
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const lock_owner = @import("lock_owner.zig");

const Allocator = std.mem.Allocator;
const sys = eb.sys;
const fsx = eb.fsx;

/// Exit status of a step that could not do its own work (`EX_SOFTWARE`).
pub const SOFTWARE: u8 = 70;
/// Exit status of a refused job directory and of a module load that fails.
pub const FAILED: u8 = 1;
/// Exit status when the command cannot be started, as a shell reports it.
pub const NOT_FOUND: u8 = 127;
/// Exit status when the command exists but cannot be executed.
pub const NOT_EXECUTABLE: u8 = 126;

const USAGE: u8 = eb.Exit.usage;
const REFUSED: u8 = eb.Exit.refused;

const root_options = [_][]const u8{ "--software", "--modules", "--state-root" };
const holding_states = "RUNNING,SUSPENDED,STOPPED,COMPLETING";
const not_walked = [_][]const u8{ "software", "modules", "reprod" };
const versioned_depth: usize = 7;
const pin_limit: usize = 16 << 20;
const git_timeout_ms: u32 = 120_000;

pub const VarFn = *const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8;

pub const BuildJobs = struct {
    squeue: []const u8,
    names: []const []const u8,
    require_clear: bool = false,

    fn retained(self: BuildJobs, status: u8) u8 {
        return if (self.require_clear and status == 0) eb.Exit.tempfail else status;
    }
};

pub const EnvPair = struct { name: []u8, value: []u8 };

pub const LmodChange = struct {
    env: []EnvPair,
    unset: [][]u8,

    pub fn deinit(self: LmodChange, gpa: Allocator) void {
        for (self.env) |e| {
            gpa.free(e.name);
            gpa.free(e.value);
        }
        gpa.free(self.env);
        for (self.unset) |n| gpa.free(n);
        gpa.free(self.unset);
    }
};

pub const LmodParse = union(enum) { ok: LmodChange, err: []u8 };
pub const PathResult = union(enum) { ok: []u8, err: []u8 };
pub const Roots = struct { software: []u8, modules: []u8 };
pub const RootsResult = union(enum) { ok: Roots, err: []u8 };
pub const Pins = union(enum) { ok: [][]u8, err: []u8 };
pub const RobotPaths = union(enum) { ok: [][]u8, err: []u8 };

const c = struct {
    extern "c" var environ: [*:null]?[*:0]u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn fnmatch(pattern: [*:0]const u8, string: [*:0]const u8, flags: c_int) c_int;
};

fn currentEnvp() zc.proc.Envp {
    return @ptrCast(c.environ);
}

fn processEnv() zc.env.Env {
    return zc.env.Env.fromEnvp(currentEnvp());
}

fn say(msg: []const u8) void {
    eb.logPrint("eb-pipeline: {s}", .{msg});
}

fn sayf(gpa: Allocator, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch {
        say("out of memory");
        return;
    };
    defer gpa.free(msg);
    say(msg);
}

fn oom() u8 {
    say("out of memory");
    return FAILED;
}

/// Replace this process with `argv`. Returns only when that fails.
pub fn execArgv(gpa: Allocator, argv: []const []const u8) u8 {
    const prog = if (argv.len == 0) {
        say("exec: no command to run");
        return FAILED;
    } else argv[0];
    const exe = resolveExe(gpa, prog) catch return oom();
    defer if (exe) |p| if (p.ptr != prog.ptr) gpa.free(p);
    const path = exe orelse {
        const msg = eb.formatErrno(gpa, .NOENT) catch return oom();
        defer gpa.free(msg);
        sayf(gpa, "cannot run {s}: {s}", .{ prog, msg });
        return NOT_FOUND;
    };
    return execveAt(gpa, path, argv);
}

fn resolveExe(gpa: Allocator, prog: []const u8) Allocator.Error!?[]u8 {
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        if (prog.len > 0 and prog[0] == '/') return try gpa.dupe(u8, prog);
        return fsx.absPath(gpa, prog) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
    const path_env = envSpan("PATH");
    return zc.proc.resolveExecutable(gpa, prog, path_env);
}

fn execveAt(gpa: Allocator, exe: []const u8, argv: []const []const u8) u8 {
    const exe_z = gpa.dupeSentinel(u8, exe, 0) catch return oom();
    defer gpa.free(exe_z);
    const c_argv = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return oom();
    defer gpa.free(c_argv);
    for (argv, 0..) |arg, i| {
        const z = gpa.dupeSentinel(u8, arg, 0) catch return oom();
        c_argv[i] = z.ptr;
    }
    const rc = linux.execve(exe_z.ptr, c_argv.ptr, currentEnvp());
    const e = linux.errno(rc);
    const msg = eb.formatErrno(gpa, e) catch return oom();
    defer gpa.free(msg);
    sayf(gpa, "cannot run {s}: {s}", .{ argv[0], msg });
    return if (e == .NOENT) NOT_FOUND else NOT_EXECUTABLE;
}

/// `path` with every symbolic link of its longest existing directory
/// ancestor resolved, and the components below that ancestor kept as written.
pub fn physical(gpa: Allocator, path: []const u8) Allocator.Error!PathResult {
    var base = try gpa.dupe(u8, path);
    var rest: std.ArrayList([]u8) = .empty;
    defer {
        for (rest.items) |part| gpa.free(part);
        rest.deinit(gpa);
    }
    while (!isExistingDir(base)) {
        if (base.len == 0 or std.mem.eql(u8, base, "/")) break;
        const name = std.fs.path.basename(base);
        if (name.len == 0 or std.mem.eql(u8, name, "/") or std.mem.eql(u8, name, base)) break;
        const parent = std.fs.path.dirname(base) orelse {
            try rest.append(gpa, try gpa.dupe(u8, name));
            gpa.free(base);
            base = try gpa.dupe(u8, "");
            break;
        };
        try rest.append(gpa, try gpa.dupe(u8, name));
        const next = try gpa.dupe(u8, parent);
        gpa.free(base);
        base = next;
    }
    const canon_in = if (base.len == 0) "." else base;
    const canon = eb.realpathAlloc(gpa, canon_in) catch |err| {
        gpa.free(base);
        return .{ .err = try eb.formatOsError(gpa, err) };
    };
    gpa.free(base);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, canon);
    gpa.free(canon);
    var i = rest.items.len;
    while (i > 0) {
        i -= 1;
        if (!(out.items.len == 1 and out.items[0] == '/')) try out.append(gpa, '/');
        try out.appendSlice(gpa, rest.items[i]);
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn isExistingDir(path: []const u8) bool {
    if (path.len == 0) return false;
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isDir();
}

/// Software and module trees EasyBuild installs into, from the environment
/// `lookup` reads. An unset or relative path is refused.
pub fn easybuildRoots(gpa: Allocator, ctx: ?*anyopaque, lookup: VarFn) Allocator.Error!RootsResult {
    const base = nonEmpty(lookup(ctx, "EASYBUILD_INSTALLPATH"));
    const software = switch (try pickRoot(gpa, ctx, lookup, "EASYBUILD_INSTALLPATH_SOFTWARE", "software", base)) {
        .err => |e| return .{ .err = e },
        .ok => |p| p,
    };
    switch (try pickRoot(gpa, ctx, lookup, "EASYBUILD_INSTALLPATH_MODULES", "modules", base)) {
        .err => |e| {
            gpa.free(software);
            return .{ .err = e };
        },
        .ok => |mods| return .{ .ok = .{ .software = software, .modules = mods } },
    }
}

fn pickRoot(gpa: Allocator, ctx: ?*anyopaque, lookup: VarFn, key: []const u8, sub: []const u8, base: ?[]const u8) Allocator.Error!PathResult {
    if (nonEmpty(lookup(ctx, key))) |v| {
        if (!std.fs.path.isAbsolute(v)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not an absolute path", .{v}) };
        }
        return .{ .ok = try gpa.dupe(u8, v) };
    }
    if (base) |b| {
        const p = try std.fs.path.join(gpa, &.{ b, sub });
        if (std.fs.path.isAbsolute(p)) return .{ .ok = p };
        const msg = try std.fmt.allocPrint(gpa, "{s} is not an absolute path", .{p});
        gpa.free(p);
        return .{ .err = msg };
    }
    return .{ .err = try std.fmt.allocPrint(gpa, "neither {s} nor EASYBUILD_INSTALLPATH is set once the modules are loaded", .{key}) };
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    if (s.len == 0) return null;
    return s;
}

/// `exec rebuild`: staged when this node has the module file, else plain.
pub fn rebuild(gpa: Allocator, module: []const u8, roots_from_env: bool, mode_file: []const u8, staged: []const []const u8, plain: []const []const u8) u8 {
    return rebuildInner(gpa, module, roots_from_env, mode_file, staged, plain) catch oom();
}

fn rebuildInner(gpa: Allocator, module_in: []const u8, roots_from_env: bool, mode_file: []const u8, staged: []const []const u8, plain: []const []const u8) Allocator.Error!u8 {
    var software: ?[]u8 = null;
    var mods_root: ?[]u8 = null;
    defer if (software) |p| gpa.free(p);
    defer if (mods_root) |p| gpa.free(p);

    const module = if (roots_from_env) blk: {
        if (std.fs.path.isAbsolute(module_in)) {
            sayf(gpa, "exec rebuild: --module {s} must be Name/version with --roots-from-env", .{module_in});
            return SOFTWARE;
        }
        switch (try easybuildRoots(gpa, null, envLookup)) {
            .err => |e| {
                defer gpa.free(e);
                sayf(gpa, "exec rebuild: {s}", .{e});
                return SOFTWARE;
            },
            .ok => |r| {
                software = r.software;
                mods_root = r.modules;
                break :blk try std.fmt.allocPrint(gpa, "{s}/all/{s}", .{ r.modules, module_in });
            },
        }
    } else try gpa.dupe(u8, module_in);
    defer gpa.free(module);

    const lua = try std.fmt.allocPrint(gpa, "{s}.lua", .{module});
    defer gpa.free(lua);
    const has_module = isFile(lua) or isFile(module);
    const mode_bytes: []const u8 = if (has_module) "staged\n" else "plain\n";
    if (try eb.writeAtomic(gpa, mode_file, mode_bytes)) |msg| {
        defer gpa.free(msg);
        sayf(gpa, "cannot write {s}: {s}", .{ mode_file, msg });
        return SOFTWARE;
    }
    if (!has_module) return execArgv(gpa, plain);

    var argv: std.ArrayList([]u8) = .empty;
    defer {
        for (argv.items) |a| gpa.free(a);
        argv.deinit(gpa);
    }
    var prev: ?[]const u8 = null;
    var ended = false;
    for (staged) |a| {
        var owned = try gpa.dupe(u8, a);
        if (!ended and prev != null and listHas(&root_options, prev.?)) {
            const given = if (software != null and std.mem.eql(u8, prev.?, "--software"))
                software.?
            else if (mods_root != null and std.mem.eql(u8, prev.?, "--modules"))
                mods_root.?
            else
                a;
            switch (try physical(gpa, given)) {
                .ok => |p| {
                    gpa.free(owned);
                    owned = p;
                },
                .err => |e| {
                    defer gpa.free(e);
                    gpa.free(owned);
                    sayf(gpa, "cannot resolve {s} on this node: {s}", .{ given, e });
                    return SOFTWARE;
                },
            }
        }
        if (!ended and std.mem.eql(u8, a, "--")) ended = true;
        prev = a;
        try argv.append(gpa, owned);
    }
    var view: std.ArrayList([]const u8) = .empty;
    defer view.deinit(gpa);
    for (argv.items) |a| try view.append(gpa, a);
    return execArgv(gpa, view.items);
}

fn envLookup(_: ?*anyopaque, name: []const u8) ?[]const u8 {
    return envSpan(name);
}

/// `exec job-dir`.
pub fn jobDir(gpa: Allocator, is_resume: bool, cmd: []const []const u8) u8 {
    return jobDirInner(gpa, is_resume, cmd) catch oom();
}

fn jobDirInner(gpa: Allocator, is_resume: bool, cmd: []const []const u8) Allocator.Error!u8 {
    const job = envCopy(gpa, "SLURM_JOB_ID") catch return oom();
    if (job == null or job.?.len == 0) {
        if (job) |j| gpa.free(j);
        say("SLURM_JOB_ID is not set, so filesystems.job_dir names no directory");
        return FAILED;
    }
    defer gpa.free(job.?);
    const template_copy = envCopy(gpa, "EB_PIPELINE_JOB_DIR") catch return oom();
    const template = template_copy orelse try gpa.dupe(u8, "");
    defer gpa.free(template);
    const user = envCopy(gpa, "SLURM_JOB_USER") catch return oom();
    defer if (user) |u| gpa.free(u);
    const user_nz: ?[]const u8 = if (user) |u| (if (u.len == 0) null else u) else null;
    const filled = (try fillJobDir(gpa, template, job.?, user_nz)) orelse {
        sayf(gpa, "filesystems.job_dir names {{user}}, and SLURM_JOB_USER does not give the user of job {s}", .{job.?});
        return FAILED;
    };
    var dir = filled;
    defer gpa.free(dir);
    if (ownedDirProblem(dir)) |why| return jobDirRefused(gpa, job.?, dir, why);
    if (is_resume) {
        const count = envCopy(gpa, "SLURM_RESTART_COUNT") catch return oom();
        defer if (count) |c0| gpa.free(c0);
        if (count != null and count.?.len > 0 and !std.mem.eql(u8, count.?, "0")) {
            if (envCopy(gpa, "EB_PIPELINE_WORKSPACE_REPO") catch return oom()) |repo| {
                defer gpa.free(repo);
                if (repo.len != 0) {
                    if (!onePathSegment(repo) or !decimalSegment(count.?)) {
                        sayf(gpa, "job {s} refuses a requeued workspace {s}.r{s}: the repository and the restart count must each be one path segment", .{ job.?, repo, count.? });
                        return FAILED;
                    }
                    const next = try std.fmt.allocPrint(gpa, "{s}/{s}.r{s}", .{ dir, repo, count.? });
                    gpa.free(dir);
                    dir = next;
                    mkdirAll(dir, 0o700) catch |err| {
                        const inner = try eb.formatOsError(gpa, err);
                        defer gpa.free(inner);
                        sayf(gpa, "job {s} cannot create {s}, which filesystems.job_dir names for a requeued job: {s}", .{ job.?, dir, inner });
                        return FAILED;
                    };
                    if (ownedDirProblem(dir) != null) return jobDirRefused(gpa, job.?, dir, "");
                }
            }
        }
    }
    if (!setEnv(gpa, "EB_PIPELINE_JOB_DIR", dir)) return FAILED;
    for ([_][]const u8{ "EASYBUILD_BUILDPATH", "EASYBUILD_TMPDIR" }) |k| {
        const cur = envCopy(gpa, k) catch return oom();
        if (cur) |v| {
            defer gpa.free(v);
            const replaced = try replaceAll(gpa, v, "{job_dir}", dir);
            defer gpa.free(replaced);
            if (!setEnv(gpa, k, replaced)) return FAILED;
        }
    }
    return execArgv(gpa, cmd);
}

fn jobDirRefused(gpa: Allocator, job: []const u8, dir: []const u8, why: []const u8) u8 {
    sayf(gpa, "job {s} has no directory {s} that it can write to, which filesystems.job_dir names{s}", .{ job, dir, why });
    return FAILED;
}

fn ownedDirProblem(path: []const u8) ?[]const u8 {
    const st = fsx.statAt(fsx.cwd, path, false) catch return "";
    if (st.isLink()) return ": it is a symbolic link";
    if (!st.isDir()) return "";
    if (st.uid != linux.geteuid()) return ": another user owns it";
    if (!writable(path)) return "";
    return null;
}

fn writable(path: []const u8) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(fsx.cwd, z.ptr, linux.W_OK, 0)) == .SUCCESS;
}

fn fillJobDir(gpa: Allocator, template: []const u8, job: []const u8, user: ?[]const u8) Allocator.Error!?[]u8 {
    const with_job = try replaceAll(gpa, template, "{job}", job);
    if (user) |u| {
        const out = try replaceAll(gpa, with_job, "{user}", u);
        gpa.free(with_job);
        return out;
    }
    if (std.mem.indexOf(u8, with_job, "{user}") != null) {
        gpa.free(with_job);
        return null;
    }
    return with_job;
}

/// `exec log-dir DIR`.
pub fn logDir(gpa: Allocator, dir: []const u8) u8 {
    return logDirInner(gpa, dir) catch oom();
}

fn logDirInner(gpa: Allocator, dir: []const u8) Allocator.Error!u8 {
    if (!std.fs.path.isAbsolute(dir)) {
        sayf(gpa, "{s} is not an absolute path", .{dir});
        return USAGE;
    }
    mkdirAll(dir, 0o777) catch |err| {
        const inner = try eb.formatOsError(gpa, err);
        defer gpa.free(inner);
        sayf(gpa, "cannot create {s}: {s}", .{ dir, inner });
        return FAILED;
    };
    const canon = eb.realpathAlloc(gpa, dir) catch |err| {
        const inner = try eb.formatOsError(gpa, err);
        defer gpa.free(inner);
        sayf(gpa, "cannot resolve {s}: {s}", .{ dir, inner });
        return FAILED;
    };
    defer gpa.free(canon);
    const line = try gpa.alloc(u8, canon.len + 1);
    defer gpa.free(line);
    @memcpy(line[0..canon.len], canon);
    line[canon.len] = '\n';
    if (try eb.writeStdoutChecked(gpa, line)) |msg| {
        defer gpa.free(msg);
        say(msg);
        return FAILED;
    }
    return 0;
}

fn deepInstallPath(p: []const u8) bool {
    if (!std.fs.path.isAbsolute(p)) return false;
    var normals: usize = 0;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return false;
        normals += 1;
    }
    return normals >= 3;
}

/// `exec clean-trees`.
pub fn cleanTrees(gpa: Allocator) u8 {
    return cleanTreesInner(gpa) catch oom();
}

fn cleanTreesInner(gpa: Allocator) Allocator.Error!u8 {
    const names = [_][]const u8{ "EASYBUILD_INSTALLPATH_MODULES", "EASYBUILD_INSTALLPATH_SOFTWARE" };
    var trees: [2][]u8 = undefined;
    var n: usize = 0;
    defer for (trees[0..n]) |t| gpa.free(t);
    for (names) |name| {
        const v = envCopy(gpa, name) catch return oom();
        if (v == null or v.?.len == 0) {
            if (v) |p| gpa.free(p);
            sayf(gpa, "{s} is not set, so no install tree is named", .{name});
            return REFUSED;
        }
        const raw = v.?;
        if (!deepInstallPath(raw)) {
            sayf(gpa, "refusing to clean {s}: not an absolute path three levels deep", .{raw});
            gpa.free(raw);
            return REFUSED;
        }
        const canon = eb.realpathAlloc(gpa, raw) catch |err| switch (err) {
            error.NotFound => {
                gpa.free(raw);
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| {
                const inner = try eb.formatOsError(gpa, e);
                defer gpa.free(inner);
                sayf(gpa, "refusing to clean {s}: cannot resolve it: {s}", .{ raw, inner });
                gpa.free(raw);
                return REFUSED;
            },
        };
        gpa.free(raw);
        if (!deepInstallPath(canon)) {
            sayf(gpa, "refusing to clean {s}: not an absolute path three levels deep", .{canon});
            gpa.free(canon);
            return REFUSED;
        }
        trees[n] = canon;
        n += 1;
    }
    for (trees[0..n]) |tree| {
        const fd = sys.openat(fsx.cwd, tree, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0) catch |err| switch (err) {
            error.NotFound => continue,
            error.SymLink => {
                sayf(gpa, "refusing to clean {s}: it is a symbolic link", .{tree});
                return REFUSED;
            },
            else => {
                const inner = try eb.formatOsError(gpa, err);
                defer gpa.free(inner);
                sayf(gpa, "cannot read {s}: {s}", .{ tree, inner });
                return FAILED;
            },
        };
        defer sys.close(fd);
        const opened = fsx.fstat(fd) catch |err| {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot read {s}: {s}", .{ tree, inner });
            return FAILED;
        };
        const named = fsx.statAt(fsx.cwd, tree, false) catch |err| {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot read {s}: {s}", .{ tree, inner });
            return FAILED;
        };
        if (named.isLink() or !opened.isDir() or opened.dev != named.dev or opened.ino != named.ino) {
            sayf(gpa, "refusing to clean {s}: it is not the directory that was resolved", .{tree});
            return REFUSED;
        }
        sayf(gpa, "cleaning {s}/*", .{tree});
        var it = fsx.DirIter.init(gpa, fd) catch return oom();
        defer it.deinit(gpa);
        while (it.next() catch |err| {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot read {s}: {s}", .{ tree, inner });
            return FAILED;
        }) |ent| {
            if (ent.name.len > 0 and ent.name[0] == '.') continue;
            const child = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ tree, ent.name });
            defer gpa.free(child);
            fsx.deleteTree(gpa, fd, ent.name) catch |err| switch (err) {
                error.NotFound => {},
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| {
                    const inner = try eb.formatOsError(gpa, e);
                    defer gpa.free(inner);
                    sayf(gpa, "cannot remove {s}: {s}", .{ child, inner });
                    return FAILED;
                },
            };
        }
    }
    return 0;
}

/// `exec clear-locks`.
pub fn clearLocks(gpa: Allocator, site_prefix: ?[]const u8, jobs: BuildJobs) u8 {
    return clearLocksInner(gpa, site_prefix, jobs) catch oom();
}

const LockEnt = struct {
    path: []u8,
    parent_dev: u64,
    parent_ino: u64,
    observed: fsx.Stat,
};

fn clearLocksInner(gpa: Allocator, site_prefix: ?[]const u8, jobs: BuildJobs) Allocator.Error!u8 {
    const sw_env = envCopy(gpa, "EASYBUILD_INSTALLPATH_SOFTWARE") catch return oom();
    if (sw_env == null or sw_env.?.len == 0) {
        if (sw_env) |p| gpa.free(p);
        say("EASYBUILD_INSTALLPATH_SOFTWARE is not set, so no locks directory is named");
        return REFUSED;
    }
    const sw = sw_env.?;
    defer gpa.free(sw);
    if (!deepInstallPath(sw)) {
        sayf(gpa, "refusing to clean {s}/.locks: not under an absolute software path three levels deep", .{sw});
        return REFUSED;
    }
    if (site_prefix) |p| {
        if (!deepInstallPath(p)) {
            sayf(gpa, "refusing to clean under {s}: not an absolute path three levels deep", .{p});
            return REFUSED;
        }
    }
    if (!std.fs.path.isAbsolute(jobs.squeue)) {
        sayf(gpa, "refusing to clean locks: squeue {s} is not an absolute path", .{jobs.squeue});
        return REFUSED;
    }

    var status: u8 = 0;
    var dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (dirs.items) |d| gpa.free(d);
        dirs.deinit(gpa);
    }
    const top = try std.fmt.allocPrint(gpa, "{s}/.locks", .{sw});
    defer gpa.free(top);
    if (fsx.statAt(fsx.cwd, top, false)) |st| {
        if (!st.isDir()) {
            sayf(gpa, "{s} is not a directory; left alone", .{top});
            status = REFUSED;
        } else {
            try dirs.append(gpa, try gpa.dupe(u8, top));
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot read {s}: {s}", .{ top, inner });
            status = FAILED;
        },
    }
    if (site_prefix) |p| try versionedLocks(gpa, p, &dirs);

    var locks: std.ArrayList(LockEnt) = .empty;
    defer {
        for (locks.items) |l| gpa.free(l.path);
        locks.deinit(gpa);
    }
    for (dirs.items) |d| {
        if (!try lockEntries(gpa, d, &locks) and status == 0) status = FAILED;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var linked: std.ArrayList([]const u8) = .empty;
    status = try clearEach(gpa, a, locks.items, jobs, status, &linked);
    for (dirs.items) |d| {
        lock_owner.sweep(a, d, linked.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| {
                const inner = try eb.formatOsError(gpa, e);
                defer gpa.free(inner);
                sayf(gpa, "cannot clean {s}: {s}", .{ d, inner });
            },
        };
    }
    return status;
}

/// A lock that its own link does not settle, so that squeue has to.
const OpenLock = struct { lock: LockEnt, free: ?lock_owner.Free };

/// Judge each lock by the process it links to, and the rest by the queue.
/// `linked` gets the files that the remaining locks name.
fn clearEach(
    gpa: Allocator,
    a: Allocator,
    locks: []const LockEnt,
    jobs: BuildJobs,
    before: u8,
    linked: *std.ArrayList([]const u8),
) Allocator.Error!u8 {
    var status = before;
    var kept = false;
    var open: std.ArrayList(OpenLock) = .empty;
    defer for (open.items) |o| if (o.free) |f| sys.close(f.fd);
    for (locks) |l| {
        const pfd = (openLockDir(l) catch null) orelse {
            try open.append(a, .{ .lock = l, .free = null });
            continue;
        };
        defer sys.close(pfd);
        switch (try lock_owner.judge(a, pfd, std.fs.path.basename(l.path))) {
            .unknown => try open.append(a, .{ .lock = l, .free = null }),
            .held => |h| {
                const who = try lock_owner.describe(a, h.record);
                if (h.trouble) |t| {
                    sayf(gpa, "kept {s}: cannot tell whether {s} holds it: {s}", .{ l.path, who, t });
                } else {
                    sayf(gpa, "kept {s}: {s} holds it", .{ l.path, who });
                }
                try linked.append(a, h.file);
                kept = true;
            },
            .free => |f| {
                if (!f.everywhere) {
                    try open.append(a, .{ .lock = l, .free = f });
                    continue;
                }
                defer sys.close(f.fd);
                if (!try clearOne(gpa, a, l, f, &status, &kept)) try linked.append(a, f.file);
            },
        }
    }
    if (open.items.len == 0) return if (kept) jobs.retained(status) else status;

    const queue = switch (try liveBuildJobs(a, jobs)) {
        .err => |m| {
            sayf(gpa, "cannot tell whether a build job holds the locks ({s}); left in place:", .{m});
            for (open.items) |o| {
                sayf(gpa, "kept {s}", .{o.lock.path});
                if (o.free) |f| try linked.append(a, f.file);
            }
            return jobs.retained(status);
        },
        .ok => |q| q,
    };
    var others_named = false;
    for (open.items) |o| {
        if (o.free) |f| {
            if (try mayStillRun(a, o.lock, f.record, queue.ids)) |why| {
                sayf(gpa, "kept {s}: {s}", .{ o.lock.path, why });
                try linked.append(a, f.file);
                kept = true;
                continue;
            }
        } else if (queue.builds.len > 0) {
            if (!others_named) for (queue.builds[1..]) |other| {
                sayf(gpa, "build job {s} ({s}) is alive too", .{ other.id, other.name });
            };
            others_named = true;
            const build = queue.builds[0];
            sayf(gpa, "kept {s}: build job {s} ({s}) is alive and may hold it", .{ o.lock.path, build.id, build.name });
            kept = true;
            continue;
        }
        const gone = try clearOne(gpa, a, o.lock, o.free, &status, &kept);
        if (!gone) if (o.free) |f| try linked.append(a, f.file);
    }
    return if (kept) jobs.retained(status) else status;
}

/// Remove one lock and report it. False when it is still there.
fn clearOne(
    gpa: Allocator,
    a: Allocator,
    lock: LockEnt,
    free: ?lock_owner.Free,
    status: *u8,
    kept: *bool,
) Allocator.Error!bool {
    const removed = removeLock(a, lock, free) catch |err| switch (err) {
        error.NotFound => return true,
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| {
            const inner = try eb.formatOsError(gpa, e);
            defer gpa.free(inner);
            sayf(gpa, "cannot remove {s}: {s}", .{ lock.path, inner });
            if (status.* == 0) status.* = FAILED;
            return false;
        },
    };
    if (!removed) {
        kept.* = true;
        sayf(gpa, "kept {s}: changed during the queue check", .{lock.path});
    } else if (free) |f| {
        sayf(gpa, "removed {s}: {s} has ended", .{ lock.path, try lock_owner.describe(a, f.record) });
    } else {
        sayf(gpa, "removed {s}", .{lock.path});
    }
    return removed;
}

/// Why a lock stays whose file is free on this node only. Null when Slurm no
/// longer lists the job of its process. squeue answers for this user alone.
fn mayStillRun(a: Allocator, lock: LockEnt, record: lock_owner.Record, ids: []const []const u8) Allocator.Error!?[]const u8 {
    const who = try lock_owner.describe(a, record);
    if (!queueId(record.job) or lock.observed.uid != sys.getuid()) {
        return try std.fmt.allocPrint(a, "{s} may hold it, and this file system does not show the locks of other nodes", .{who});
    }
    if (listHas(ids, record.job)) return try std.fmt.allocPrint(a, "{s} may hold it, because its job is alive", .{who});
    return null;
}

const JobRow = struct { id: []const u8, name: []const u8 };
/// The live jobs of this user: the builds of this target, and every ID.
const Queue = struct { builds: []const JobRow, ids: []const []const u8 };
const LiveResult = union(enum) { ok: Queue, err: []u8 };
const BytesResult = union(enum) { ok: []u8, err: []u8 };
const StepFail = struct { code: u8, msg: []u8 };
const StepResult = union(enum) { ok: u8, err: StepFail };

/// The directory of a lock, or null when another one is in its place.
fn openLockDir(lock: LockEnt) sys.Error!?sys.fd_t {
    const pfd = try sys.openat(fsx.cwd, std.fs.path.dirname(lock.path) orelse ".", .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    errdefer sys.close(pfd);
    const dir = try fsx.fstat(pfd);
    if (dir.dev == lock.parent_dev and dir.ino == lock.parent_ino) return pfd;
    sys.close(pfd);
    return null;
}

/// A build can exchange a lock while squeue runs. Recheck through the
/// directory we will unlink from and leave a changed entry for the next scan.
fn removeLock(a: Allocator, lock: LockEnt, free: ?lock_owner.Free) (sys.Error || Allocator.Error)!bool {
    const pfd = (try openLockDir(lock)) orelse return false;
    defer sys.close(pfd);
    const base = std.fs.path.basename(lock.path);
    const now = try fsx.statAt(pfd, base, false);
    const old = lock.observed;
    if (now.dev != old.dev or now.ino != old.ino or now.mode != old.mode or
        now.ctime.sec != old.ctime.sec or now.ctime.nsec != old.ctime.nsec) return false;

    if (now.isDir()) {
        // Another lock can link to the same file. What a process left that has
        // ended on every node goes once all locks are judged.
        try lock_owner.unlink(a, pfd, base, if (free) |f| (if (f.everywhere) null else f.file) else null);
    } else {
        try sys.unlinkat(pfd, base, 0);
    }
    return true;
}

fn realDir(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    return st.isDir();
}

fn versionedLocks(gpa: Allocator, prefix: []const u8, dirs: *std.ArrayList([]u8)) Allocator.Error!void {
    const versions = try std.fmt.allocPrint(gpa, "{s}/versions", .{prefix});
    defer gpa.free(versions);
    const fd = sys.openat(fsx.cwd, versions, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch {
        return;
    };
    defer sys.close(fd);
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    while (true) {
        const ent = (it.next() catch break) orelse break;
        const ty = fsx.entryType(fd, ent) catch continue;
        if (ty != linux.DT.DIR) continue;
        const linux_path = try std.fmt.allocPrint(gpa, "{s}/{s}/software/linux", .{ versions, ent.name });
        defer gpa.free(linux_path);
        if (!realDir(linux_path)) continue;
        try walkVersioned(gpa, linux_path, 0, dirs);
    }
}

fn walkVersioned(gpa: Allocator, dir: []const u8, depth: usize, dirs: *std.ArrayList([]u8)) Allocator.Error!void {
    if (depth >= versioned_depth) return;
    const fd = sys.openat(fsx.cwd, dir, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0) catch {
        return;
    };
    defer sys.close(fd);
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    while (true) {
        const ent = (it.next() catch break) orelse break;
        if (ent.name.len == 0 or ent.name[0] == '.') continue;
        const ty = fsx.entryType(fd, ent) catch continue;
        if (ty != linux.DT.DIR) continue;
        const child = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, ent.name });
        defer gpa.free(child);
        if (std.mem.eql(u8, ent.name, "software")) {
            const locks = try std.fmt.allocPrint(gpa, "{s}/.locks", .{child});
            defer gpa.free(locks);
            if (realDir(locks)) try dirs.append(gpa, try gpa.dupe(u8, locks));
        }
        if (!listHas(&not_walked, ent.name)) try walkVersioned(gpa, child, depth + 1, dirs);
    }
}

fn lockEntries(gpa: Allocator, dir: []const u8, locks: *std.ArrayList(LockEnt)) Allocator.Error!bool {
    const fd = sys.openat(fsx.cwd, dir, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0) catch |err| {
        const inner = eb.formatOsError(gpa, err) catch return error.OutOfMemory;
        defer gpa.free(inner);
        sayf(gpa, "cannot read {s}: {s}", .{ dir, inner });
        return false;
    };
    defer sys.close(fd);
    const parent = fsx.fstat(fd) catch |err| {
        const inner = try eb.formatOsError(gpa, err);
        defer gpa.free(inner);
        sayf(gpa, "cannot inspect {s}: {s}", .{ dir, inner });
        return false;
    };
    var it = fsx.DirIter.init(gpa, fd) catch return error.OutOfMemory;
    defer it.deinit(gpa);
    while (it.next() catch |err| {
        const inner = eb.formatOsError(gpa, err) catch return error.OutOfMemory;
        defer gpa.free(inner);
        sayf(gpa, "cannot read {s}: {s}", .{ dir, inner });
        return false;
    }) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".lock")) continue;
        const observed = fsx.statAt(fd, ent.name, false) catch |err| switch (err) {
            error.NotFound => continue,
            else => |e| {
                const inner = try eb.formatOsError(gpa, e);
                defer gpa.free(inner);
                sayf(gpa, "cannot inspect {s}/{s}: {s}", .{ dir, ent.name, inner });
                return false;
            },
        };
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, ent.name });
        errdefer gpa.free(path);
        try locks.append(gpa, .{
            .path = path,
            .parent_dev = parent.dev,
            .parent_ino = parent.ino,
            .observed = observed,
        });
    }
    return true;
}

/// `gpa` is an arena: the parts of the answer are never freed one by one.
fn liveBuildJobs(gpa: Allocator, jobs: BuildJobs) Allocator.Error!LiveResult {
    const uid_s = try std.fmt.allocPrint(gpa, "{d}", .{sys.getuid()});
    defer gpa.free(uid_s);
    const argv = [_][]const u8{
        jobs.squeue, "--all", "-h", "-u", uid_s, "-t", holding_states, "-o", "%i:%j",
    };
    const ran = zc.proc.run(gpa, jobs.squeue, &argv, currentEnvp(), .{
        .stdout_limit = 4 << 20,
        .stderr_limit = 64 << 10,
        .timeout_ms = null,
        .new_session = false,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const inner = if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ jobs.squeue, inner }) };
    };
    defer ran.deinit(gpa);
    if (!(ran.term == .exited and ran.term.exited == 0)) {
        const status = try statusText(gpa, ran.term);
        defer gpa.free(status);
        const err_txt = trimAscii(ran.stderr);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} exited with {s}: {s}", .{ jobs.squeue, status, err_txt }) };
    }
    const own = envSpan("SLURM_JOB_ID");
    var builds: std.ArrayList(JobRow) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    const text = ran.stdout;
    while (start < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const line = text[start..nl];
        start = nl + 1;
        // A partial response cannot establish that no job holds the lock.
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return unknownQueue(gpa);
        const id = line[0..colon];
        const name = line[colon + 1 ..];
        if (!queueId(id) or name.len == 0 or trimAscii(name).len != name.len) return unknownQueue(gpa);
        const kept_id = try gpa.dupe(u8, id);
        try ids.append(gpa, kept_id);
        if (own) |o| if (std.mem.eql(u8, o, id)) continue;
        if (!listHas(jobs.names, name)) continue;
        try builds.append(gpa, .{ .id = kept_id, .name = try gpa.dupe(u8, name) });
    }
    return .{ .ok = .{ .builds = builds.items, .ids = ids.items } };
}

fn unknownQueue(gpa: Allocator) Allocator.Error!LiveResult {
    return .{ .err = try gpa.dupe(u8, "unrecognized squeue job ID or name") };
}

/// Slurm prints arrays as JOB_INDEX and heterogeneous jobs as JOB+OFFSET.
fn queueId(text: []const u8) bool {
    if (text.len == 0 or text[0] == '0') return false;
    const sep = std.mem.indexOfAny(u8, text, "_+") orelse text.len;
    if (sep == 0 or sep + 1 == text.len) return false;
    for (text, 0..) |byte, i| {
        if (i != sep and !std.ascii.isDigit(byte)) return false;
    }
    return true;
}

fn isSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |b| if (!((b >= '0' and b <= '9') or (b >= 'a' and b <= 'f'))) return false;
    return true;
}

/// The operation id of a cache finalisation, at most 128 bytes.
pub fn cacheOperation(gpa: Allocator, run_id: []const u8, target: []const u8) Allocator.Error![]u8 {
    const raw = try std.fmt.allocPrint(gpa, "{s}-{s}", .{ run_id, target });
    defer gpa.free(raw);
    const n = @min(raw.len, 128);
    const out = try gpa.alloc(u8, n);
    for (raw[0..n], 0..) |b, i| {
        out[i] = if (std.ascii.isAlphanumeric(b) or b == '_' or b == '-') b else '_';
    }
    return out;
}

/// `exec cache-finalize -- CMD...`.
pub fn cacheFinalize(gpa: Allocator, cmd: []const []const u8) u8 {
    return switch (cacheFinalizeSteps(gpa, cmd) catch return oom()) {
        .ok => |code| code,
        .err => |f| blk: {
            defer gpa.free(f.msg);
            say(f.msg);
            break :blk f.code;
        },
    };
}

fn cacheFinalizeSteps(gpa: Allocator, cmd: []const []const u8) Allocator.Error!StepResult {
    if (cmd.len == 0) return .{ .err = .{ .code = USAGE, .msg = try gpa.dupe(u8, "cache-finalize: no command to run") } };
    const config = (try envCopy(gpa, "EB_PIPELINE_CACHE_CONFIG")) orelse {
        return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "EB_PIPELINE_CACHE_CONFIG is not set") } };
    };
    defer gpa.free(config);
    if (config.len == 0) return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "EB_PIPELINE_CACHE_CONFIG is not set") } };
    const want = (try envCopy(gpa, "EB_PIPELINE_CACHE_CONFIG_SHA256")) orelse {
        return .{ .err = .{ .code = REFUSED, .msg = try std.fmt.allocPrint(gpa, "{s} has no pinned SHA-256: set config_sha256 in the target's [[caches.targets]] entry", .{config}) } };
    };
    defer gpa.free(want);
    if (!isSha256(want)) {
        return .{ .err = .{ .code = REFUSED, .msg = try std.fmt.allocPrint(gpa, "{s} has no pinned SHA-256: set config_sha256 in the target's [[caches.targets]] entry", .{config}) } };
    }
    const init_mod = (try envCopy(gpa, "EB_PIPELINE_CACHE_INIT_MODULE")) orelse {
        return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "no init module: set init_module in [caches] or in the target's entry") } };
    };
    defer gpa.free(init_mod);
    if (init_mod.len == 0) return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "no init module: set init_module in [caches] or in the target's entry") } };

    var bindings_path: ?[]u8 = null;
    var bindings_sha: ?[]u8 = null;
    defer if (bindings_path) |p| gpa.free(p);
    defer if (bindings_sha) |p| gpa.free(p);
    if (try envCopy(gpa, "EB_PIPELINE_CACHE_BINDINGS")) |b| {
        if (b.len == 0) {
            gpa.free(b);
        } else {
            const sha = (try envCopy(gpa, "EB_PIPELINE_CACHE_BINDINGS_SHA256")) orelse {
                gpa.free(b);
                return .{ .err = .{ .code = REFUSED, .msg = try std.fmt.allocPrint(gpa, "{s} has no pinned SHA-256: set caches.bindings_sha256", .{b}) } };
            };
            if (sha.len == 0 or !isSha256(sha)) {
                const msg = try std.fmt.allocPrint(gpa, "{s} has no pinned SHA-256: set caches.bindings_sha256", .{b});
                gpa.free(b);
                gpa.free(sha);
                return .{ .err = .{ .code = REFUSED, .msg = msg } };
            }
            bindings_path = b;
            bindings_sha = sha;
        }
    }

    const lmod_cmd = (try envCopy(gpa, "EB_PIPELINE_LMOD_CMD")) orelse (try envCopy(gpa, "LMOD_CMD")) orelse {
        return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job") } };
    };
    defer gpa.free(lmod_cmd);
    if (lmod_cmd.len == 0) return .{ .err = .{ .code = REFUSED, .msg = try gpa.dupe(u8, "no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job") } };

    const keep_src = (try envCopy(gpa, "EB_PIPELINE_CACHE_KEEP_ENV")) orelse try gpa.dupe(u8, "");
    defer gpa.free(keep_src);
    var kept: std.ArrayList(KeptEnv) = .empty;
    defer {
        for (kept.items) |k| {
            gpa.free(k.name);
            if (k.value) |v| gpa.free(v);
        }
        kept.deinit(gpa);
    }
    var ks: usize = 0;
    while (ks < keep_src.len) {
        while (ks < keep_src.len and isAsciiWs(keep_src[ks])) ks += 1;
        const begin = ks;
        while (ks < keep_src.len and !isAsciiWs(keep_src[ks])) ks += 1;
        if (begin == ks) break;
        const name = keep_src[begin..ks];
        const value = try envCopy(gpa, name);
        try kept.append(gpa, .{ .name = try gpa.dupe(u8, name), .value = if (value) |v| (if (v.len == 0) blk: {
            gpa.free(v);
            break :blk null;
        } else v) else null });
    }

    const purge = [_][]const u8{"purge"};
    switch (try lmodApply(gpa, lmod_cmd, &purge)) {
        .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
        .ok => {},
    }
    const load_init = [_][]const u8{ "load", init_mod };
    switch (try lmodApply(gpa, lmod_cmd, &load_init)) {
        .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
        .ok => {},
    }
    if (try keptDrift(gpa, kept.items, init_mod)) |msg| return .{ .err = .{ .code = REFUSED, .msg = msg } };
    const mods_src = (try envCopy(gpa, "EB_PIPELINE_CACHE_MODULES")) orelse try gpa.dupe(u8, "");
    defer gpa.free(mods_src);
    var ms: usize = 0;
    while (ms < mods_src.len) {
        while (ms < mods_src.len and isAsciiWs(mods_src[ms])) ms += 1;
        const begin = ms;
        while (ms < mods_src.len and !isAsciiWs(mods_src[ms])) ms += 1;
        if (begin == ms) break;
        const one = [_][]const u8{ "load", mods_src[begin..ms] };
        switch (try lmodApply(gpa, lmod_cmd, &one)) {
            .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
            .ok => {},
        }
        if (try keptDrift(gpa, kept.items, mods_src[begin..ms])) |msg| return .{ .err = .{ .code = REFUSED, .msg = msg } };
    }

    var bindings_copy: ?[]u8 = null;
    defer if (bindings_copy) |p| {
        sys.unlinkat(fsx.cwd, p, 0) catch {};
        gpa.free(p);
    };
    if (bindings_path) |b| {
        const pinned_body = switch (try readPinned(gpa, b, bindings_sha.?)) {
            .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
            .ok => |body| body,
        };
        defer gpa.free(pinned_body);
        bindings_copy = switch (try privateCopy(gpa, pinned_body)) {
            .err => |e| return .{ .err = .{ .code = FAILED, .msg = e } },
            .ok => |p| p,
        };
        if (!setEnv(gpa, "EB_LMOD_CACHE_BINDINGS", bindings_copy.?)) return .{ .err = .{ .code = FAILED, .msg = try gpa.dupe(u8, "out of memory") } };
        if (!setEnv(gpa, "EB_LMOD_CACHE_BINDINGS_SHA256", bindings_sha.?)) return .{ .err = .{ .code = FAILED, .msg = try gpa.dupe(u8, "out of memory") } };
    }

    const pinned = switch (try readPinned(gpa, config, want)) {
        .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
        .ok => |body| body,
    };
    var body = pinned;
    defer gpa.free(body);
    if (try envCopy(gpa, "EB_PIPELINE_CACHE_MODULE_ENV")) |table| {
        defer gpa.free(table);
        if (table.len != 0) {
            switch (try bindModuleEnv(gpa, body, table)) {
                .err => |e| return .{ .err = .{ .code = REFUSED, .msg = e } },
                .ok => |next| {
                    gpa.free(body);
                    body = next;
                },
            }
        }
    }
    const run_id = (try envCopy(gpa, "EB_PIPELINE_RUN_ID")) orelse try gpa.dupe(u8, "run");
    defer gpa.free(run_id);
    const target = (try envCopy(gpa, "EB_PIPELINE_TARGET")) orelse try gpa.dupe(u8, "target");
    defer gpa.free(target);
    const run_nz = if (run_id.len == 0) "run" else run_id;
    const target_nz = if (target.len == 0) "target" else target;
    const operation = try cacheOperation(gpa, run_nz, target_nz);
    defer gpa.free(operation);
    if (!setEnv(gpa, "EB_PIPELINE_CACHE_OPERATION", operation)) return .{ .err = .{ .code = FAILED, .msg = try gpa.dupe(u8, "out of memory") } };

    const copy = switch (try privateCopy(gpa, body)) {
        .err => |e| return .{ .err = .{ .code = FAILED, .msg = e } },
        .ok => |p| p,
    };
    defer gpa.free(copy);
    defer sys.unlinkat(fsx.cwd, copy, 0) catch {};
    if (!setEnv(gpa, "EB_PIPELINE_CACHE_BOUND_CONFIG", copy)) return .{ .err = .{ .code = FAILED, .msg = try gpa.dupe(u8, "out of memory") } };

    var argv: std.ArrayList([]u8) = .empty;
    defer {
        for (argv.items) |w| gpa.free(w);
        argv.deinit(gpa);
    }
    for (cmd) |w| {
        const expanded = (try expandVars(gpa, w, null, envLookupNonEmpty)) orelse {
            return .{ .err = .{ .code = REFUSED, .msg = try std.fmt.allocPrint(gpa, "`{s}` names a variable that is not set, or a `${{` that is not closed", .{w}) } };
        };
        try argv.append(gpa, expanded);
    }
    var view: std.ArrayList([]const u8) = .empty;
    defer view.deinit(gpa);
    for (argv.items) |w| try view.append(gpa, w);
    const exe = resolveExe(gpa, view.items[0]) catch return error.OutOfMemory;
    const abs = exe orelse {
        return .{ .err = .{ .code = FAILED, .msg = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ view.items[0], "No such file or directory (os error 2)" }) } };
    };
    defer gpa.free(abs);
    const ran = zc.proc.run(gpa, abs, view.items, currentEnvp(), .{
        .stdout_fd = 1,
        .stderr_fd = 2,
        .timeout_ms = null,
        .new_session = false,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const inner = if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .err = .{ .code = FAILED, .msg = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ view.items[0], inner }) } };
    };
    defer ran.deinit(gpa);
    const code = ran.term.code();
    return .{ .ok = if (code > 255) 255 else @intCast(code) };
}

fn envLookupNonEmpty(_: ?*anyopaque, name: []const u8) ?[]const u8 {
    return nonEmpty(envSpan(name));
}

fn readPinned(gpa: Allocator, path: []const u8, want: []const u8) Allocator.Error!BytesResult {
    const fd = eb.openRegularFile(path) catch |err| {
        const inner = try eb.formatOsError(gpa, err);
        defer gpa.free(inner);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s}: not a regular file that can be read: {s}", .{ path, inner }) };
    };
    defer sys.close(fd);
    var body: std.ArrayList(u8) = .empty;
    var taken = false;
    defer if (!taken) body.deinit(gpa);
    var buf: [1 << 16]u8 = undefined;
    while (body.items.len <= pin_limit) {
        const room = pin_limit + 1 - body.items.len;
        const n = sys.read(fd, buf[0..@min(buf.len, room)]) catch |err| {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read {s}: {s}", .{ path, inner }) };
        };
        if (n == 0) break;
        try body.appendSlice(gpa, buf[0..n]);
    }
    if (body.items.len > pin_limit) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is larger than {d} bytes", .{ path, pin_limit }) };
    }
    const got = eb.sha256Hex(body.items);
    if (!std.mem.eql(u8, &got, want)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} has SHA-256 {s}, not the pinned {s}; a rollout that rewrites it updates the pin in the site file in the same change", .{ path, got, want }) };
    }
    const slice = try body.toOwnedSlice(gpa);
    taken = true;
    return .{ .ok = slice };
}

fn privateCopy(gpa: Allocator, body: []const u8) Allocator.Error!BytesResult {
    const parent = nonEmpty(envSpan("TMPDIR")) orelse "/tmp";
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const nanos: u64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
    const pid = linux.getpid();
    var n: u32 = 0;
    while (n < 100) : (n += 1) {
        const path = try std.fmt.allocPrint(gpa, "{s}/eb-pipeline-cache-config.{d}.{d}.{d}", .{ parent, pid, nanos, n });
        const fd = sys.openat(fsx.cwd, path, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
        }, 0o600) catch |err| switch (err) {
            error.Exists => {
                gpa.free(path);
                continue;
            },
            else => {
                gpa.free(path);
                const inner = try eb.formatOsError(gpa, err);
                defer gpa.free(inner);
                return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a file in {s}: {s}", .{ parent, inner }) };
            },
        };
        sys.writeAll(fd, body) catch |err| {
            sys.close(fd);
            sys.unlinkat(fsx.cwd, path, 0) catch {};
            gpa.free(path);
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot write a temporary file: {s}", .{inner}) };
        };
        sys.close(fd);
        return .{ .ok = path };
    }
    return .{ .err = try std.fmt.allocPrint(gpa, "cannot create a file in {s}", .{parent}) };
}

fn bindModuleEnv(gpa: Allocator, body: []const u8, table: []const u8) Allocator.Error!BytesResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table_v = zc.json.parse(arena, table) catch {
        return .{ .err = try gpa.dupe(u8, "EB_PIPELINE_CACHE_MODULE_ENV is not JSON: invalid JSON") };
    };
    const table_py = zc.json.toPy(arena, table_v) catch {
        return .{ .err = try gpa.dupe(u8, "EB_PIPELINE_CACHE_MODULE_ENV is not JSON: invalid JSON") };
    };
    if (table_py != .list) {
        return .{ .err = try gpa.dupe(u8, "EB_PIPELINE_CACHE_MODULE_ENV is not a list of [[modules.env]] entries") };
    }
    const body_v = zc.json.parse(arena, std.mem.trim(u8, body, " \t\r\n")) catch {
        return .{ .err = try gpa.dupe(u8, "the cache configuration is not JSON: invalid JSON") };
    };
    const body_py = zc.json.toPy(arena, body_v) catch {
        return .{ .err = try gpa.dupe(u8, "the cache configuration is not JSON: invalid JSON") };
    };
    if (body_py != .dict) {
        return .{ .err = try gpa.dupe(u8, "[[modules.env]] needs a cache configuration with a projection: only a projected module can carry site settings") };
    }
    var proj: ?zc.json.Py = null;
    for (body_py.dict) |e| if (std.mem.eql(u8, e.key, "projection")) {
        proj = e.value;
    };
    const projection = proj orelse {
        return .{ .err = try gpa.dupe(u8, "[[modules.env]] needs a cache configuration with a projection: only a projected module can carry site settings") };
    };
    if (projection != .dict) {
        return .{ .err = try gpa.dupe(u8, "[[modules.env]] needs a cache configuration with a projection: only a projected module can carry site settings") };
    }
    for (projection.dict) |e| if (std.mem.eql(u8, e.key, "module_env")) {
        return .{ .err = try gpa.dupe(u8, "the cache configuration already has projection.module_env: write the settings in the site file's [[modules.env]] instead") };
    };
    const proj_entries = try arena.alloc(zc.json.Py.Entry, projection.dict.len + 1);
    @memcpy(proj_entries[0..projection.dict.len], projection.dict);
    proj_entries[projection.dict.len] = .{ .key = "module_env", .value = table_py };
    const cfg_entries = try arena.alloc(zc.json.Py.Entry, body_py.dict.len);
    for (body_py.dict, 0..) |e, i| {
        cfg_entries[i] = if (std.mem.eql(u8, e.key, "projection"))
            .{ .key = e.key, .value = .{ .dict = proj_entries } }
        else
            e;
    }
    const pretty = try zc.json.dumps(gpa, .{ .dict = cfg_entries }, 2, true);
    defer gpa.free(pretty);
    const out = try gpa.alloc(u8, pretty.len + 1);
    @memcpy(out[0..pretty.len], pretty);
    out[pretty.len] = '\n';
    return .{ .ok = out };
}

/// `exec env-dump FILE`.
pub fn envDump(gpa: Allocator, file: []const u8) u8 {
    return envDumpInner(gpa, file) catch oom();
}

fn envDumpInner(gpa: Allocator, file: []const u8) Allocator.Error!u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var i: usize = 0;
    const envp = c.environ;
    while (envp[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (std.mem.indexOfScalar(u8, s, '=') == null) continue;
        try out.appendSlice(gpa, s);
        try out.append(gpa, 0);
    }
    if (std.mem.eql(u8, file, "-")) {
        const saved = sys.ignorePipeSignal();
        defer saved.restore();
        sys.writeAll(1, out.items) catch |err| {
            if (sys.last_errno == .PIPE) {
                sayf(gpa, "cannot write the environment to standard output: {s}", .{"Broken pipe (os error 32)"});
                return FAILED;
            }
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot write the environment to standard output: {s}", .{inner});
            return FAILED;
        };
        return 0;
    }
    if (try eb.writeAtomic(gpa, file, out.items)) |msg| {
        defer gpa.free(msg);
        sayf(gpa, "cannot write {s}: {s}", .{ file, msg });
        return FAILED;
    }
    return 0;
}

/// `exec capture FILE -- CMD...`.
pub fn capture(gpa: Allocator, file: []const u8, cmd: []const []const u8) u8 {
    const fd = sys.openat(fsx.cwd, file, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
    }, 0o666) catch |err| {
        const inner = eb.formatOsError(gpa, err) catch return oom();
        defer gpa.free(inner);
        sayf(gpa, "cannot write {s}: {s}", .{ file, inner });
        return FAILED;
    };
    if (fd != 1) {
        const rc = linux.dup2(fd, 1);
        if (linux.errno(rc) != .SUCCESS) {
            const inner = eb.formatErrno(gpa, linux.errno(rc)) catch {
                sys.close(fd);
                return oom();
            };
            defer gpa.free(inner);
            sys.close(fd);
            sayf(gpa, "cannot redirect standard output to {s}: {s}", .{ file, inner });
            return FAILED;
        }
        sys.close(fd);
    }
    return execArgv(gpa, cmd);
}

fn lmodApply(gpa: Allocator, cmd: []const u8, args: []const []const u8) Allocator.Error!union(enum) { ok: void, err: []u8 } {
    var what: std.ArrayList(u8) = .empty;
    defer what.deinit(gpa);
    for (args, 0..) |a, i| {
        if (i > 0) try what.append(gpa, ' ');
        try what.appendSlice(gpa, a);
    }
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, cmd);
    try argv.append(gpa, "json");
    for (args) |a| try argv.append(gpa, a);
    const exe = resolveExe(gpa, cmd) catch return error.OutOfMemory;
    const abs = exe orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "module {s}: cannot run {s}: No such file or directory (os error 2)", .{ what.items, cmd }) };
    };
    defer gpa.free(abs);
    const ran = zc.proc.run(gpa, abs, argv.items, currentEnvp(), .{
        .stdout_limit = 16 << 20,
        .stderr_fd = 2,
        .timeout_ms = null,
        .new_session = false,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const inner = if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ cmd, inner }) };
    };
    defer ran.deinit(gpa);
    switch (try parseLmodJson(gpa, ran.stdout)) {
        .err => |e| {
            defer gpa.free(e);
            return .{ .err = try std.fmt.allocPrint(gpa, "module {s}: {s}", .{ what.items, e }) };
        },
        .ok => |change| {
            defer change.deinit(gpa);
            if (!(ran.term == .exited and ran.term.exited == 0)) {
                const status = try statusText(gpa, ran.term);
                defer gpa.free(status);
                return .{ .err = try std.fmt.allocPrint(gpa, "module {s}: Lmod exited {s}", .{ what.items, status }) };
            }
            for (change.env) |e| if (!setEnv(gpa, e.name, e.value)) return error.OutOfMemory;
            for (change.unset) |n| unsetEnv(gpa, n);
            return .{ .ok = {} };
        },
    }
}

/// `exec modules -- CMD...`.
pub fn modules(gpa: Allocator, cmd: []const []const u8) u8 {
    return modulesInner(gpa, cmd) catch oom();
}

fn modulesInner(gpa: Allocator, cmd: []const []const u8) Allocator.Error!u8 {
    const lmod_cmd = (try envCopy(gpa, "EB_PIPELINE_LMOD_CMD")) orelse (try envCopy(gpa, "LMOD_CMD")) orelse {
        say("no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job");
        return FAILED;
    };
    defer gpa.free(lmod_cmd);
    if (lmod_cmd.len == 0) {
        say("no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job");
        return FAILED;
    }
    if (nonEmpty(envSpan("EB_PIPELINE_UNUSE_PATH")) != null) {
        if (!setEnv(gpa, "MODULEPATH", "")) return oom();
    }
    const purge = [_][]const u8{"purge"};
    switch (try lmodApply(gpa, lmod_cmd, &purge)) {
        .err => |e| {
            defer gpa.free(e);
            say(e);
            return FAILED;
        },
        .ok => {},
    }
    if (try envCopy(gpa, "EESSI_SITE_BOOTSTRAP_MODULEPATH")) |b| {
        defer gpa.free(b);
        if (b.len != 0) {
            const use = [_][]const u8{ "use", b };
            switch (try lmodApply(gpa, lmod_cmd, &use)) {
                .err => |e| {
                    defer gpa.free(e);
                    say(e);
                    return FAILED;
                },
                .ok => {},
            }
        }
    }
    const names = (try envCopy(gpa, "EB_PIPELINE_MODULES")) orelse try gpa.dupe(u8, "");
    defer gpa.free(names);
    var i: usize = 0;
    while (i < names.len) {
        while (i < names.len and isAsciiWs(names[i])) i += 1;
        const begin = i;
        while (i < names.len and !isAsciiWs(names[i])) i += 1;
        if (begin == i) break;
        const load = [_][]const u8{ "load", names[begin..i] };
        switch (try lmodApply(gpa, lmod_cmd, &load)) {
            .err => |e| {
                defer gpa.free(e);
                say(e);
                return FAILED;
            },
            .ok => {},
        }
    }
    return execArgv(gpa, cmd);
}

/// Parse `$LMOD_CMD json` output.
pub fn parseLmodJson(gpa: Allocator, text_in: []const u8) Allocator.Error!LmodParse {
    const text = trimAscii(text_in);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = zc.json.parse(arena, text) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "Lmod printed no JSON result ({s})", .{"invalid JSON"}) };
    };
    const py = zc.json.toPy(arena, value) catch {
        return .{ .err = try std.fmt.allocPrint(gpa, "Lmod printed no JSON result ({s})", .{"invalid JSON"}) };
    };
    if (py != .dict) return .{ .err = try gpa.dupe(u8, "Lmod reported a failure") };
    var status_ok = false;
    for (py.dict) |e| if (std.mem.eql(u8, e.key, "_mlstatus")) {
        status_ok = e.value == .bool and e.value.bool;
    };
    if (!status_ok) return .{ .err = try gpa.dupe(u8, "Lmod reported a failure") };

    var env: std.ArrayList(EnvPair) = .empty;
    var unset: std.ArrayList([]u8) = .empty;
    var taken = false;
    defer if (!taken) {
        for (env.items) |e| {
            gpa.free(e.name);
            gpa.free(e.value);
        }
        env.deinit(gpa);
        for (unset.items) |n| gpa.free(n);
        unset.deinit(gpa);
    };
    for (py.dict) |e| if (std.mem.eql(u8, e.key, "env") and e.value == .dict) {
        for (e.value.dict) |member| {
            if (member.value != .str) {
                return .{ .err = try std.fmt.allocPrint(gpa, "Lmod set {s} to a value that is not text", .{member.key}) };
            }
            try env.append(gpa, .{ .name = try gpa.dupe(u8, member.key), .value = try gpa.dupe(u8, member.value.str) });
        }
    };
    for (py.dict) |e| if (std.mem.eql(u8, e.key, "unset")) {
        switch (e.value) {
            .list => |items| {
                for (items) |item| {
                    if (item != .str) return .{ .err = try gpa.dupe(u8, "Lmod named a variable to unset that is not text") };
                    try unset.append(gpa, try gpa.dupe(u8, item.str));
                }
            },
            .dict => |members| {
                for (members) |member| {
                    if (member.value != .str) return .{ .err = try gpa.dupe(u8, "Lmod named a variable to unset that is not text") };
                    try unset.append(gpa, try gpa.dupe(u8, member.value.str));
                }
            },
            else => {},
        }
    };
    const env_s = try env.toOwnedSlice(gpa);
    const unset_s = try unset.toOwnedSlice(gpa);
    taken = true;
    return .{ .ok = .{ .env = env_s, .unset = unset_s } };
}

/// `template` with each `${NAME}` replaced. Null when a name is unset or
/// empty, or a `${` is not closed.
pub fn expandVars(gpa: Allocator, template: []const u8, ctx: ?*anyopaque, lookup: VarFn) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = template;
    while (std.mem.indexOf(u8, rest, "${")) |i| {
        try out.appendSlice(gpa, rest[0..i]);
        const after = rest[i + 2 ..];
        const j = std.mem.indexOfScalar(u8, after, '}') orelse {
            out.deinit(gpa);
            return null;
        };
        const value = lookup(ctx, after[0..j]) orelse {
            out.deinit(gpa);
            return null;
        };
        if (value.len == 0) {
            out.deinit(gpa);
            return null;
        }
        try out.appendSlice(gpa, value);
        rest = after[j + 1 ..];
    }
    try out.appendSlice(gpa, rest);
    return try out.toOwnedSlice(gpa);
}

/// Whether `s` matches the shell pattern `pattern`, as fnmatch(3) with no flags.
pub fn fnmatch(pattern: []const u8, s: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, 0) != null or std.mem.indexOfScalar(u8, s, 0) != null) return false;
    const pz = std.heap.page_allocator.dupeSentinel(u8, pattern, 0) catch return false;
    defer std.heap.page_allocator.free(pz);
    const sz = std.heap.page_allocator.dupeSentinel(u8, s, 0) catch return false;
    defer std.heap.page_allocator.free(sz);
    return c.fnmatch(pz.ptr, sz.ptr, 0) == 0;
}

/// Installed module trees from templates, then matching MODULEPATH entries.
pub fn shardModuleDirs(gpa: Allocator, templates: []const []const u8, matches: []const []const u8, ctx: ?*anyopaque, lookup: VarFn) Allocator.Error![][]u8 {
    var dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (dirs.items) |d| gpa.free(d);
        dirs.deinit(gpa);
    }
    for (templates) |t| {
        if (try expandVars(gpa, t, ctx, lookup)) |p| try dirs.append(gpa, p);
    }
    const modulepath = lookup(ctx, "MODULEPATH") orelse "";
    var start: usize = 0;
    while (start <= modulepath.len) {
        const colon = std.mem.indexOfScalarPos(u8, modulepath, start, ':') orelse modulepath.len;
        const entry = modulepath[start..colon];
        start = if (colon < modulepath.len) colon + 1 else modulepath.len + 1;
        if (entry.len == 0) continue;
        var matched = false;
        for (matches) |g| if (fnmatch(g, entry)) {
            matched = true;
            break;
        };
        if (!matched) continue;
        const stripped = if (entry.len > 0 and entry[entry.len - 1] == '/') entry[0 .. entry.len - 1] else entry;
        try dirs.append(gpa, try gpa.dupe(u8, stripped));
    }
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |d| gpa.free(d);
        out.deinit(gpa);
    }
    for (dirs.items) |d| {
        const full = if (std.mem.endsWith(u8, d, "/modules"))
            try std.fmt.allocPrint(gpa, "{s}/all", .{d})
        else
            try gpa.dupe(u8, d);
        var seen = false;
        for (out.items) |prev| if (std.mem.eql(u8, prev, full)) {
            seen = true;
            break;
        };
        if (seen or !isExistingDir(full)) {
            gpa.free(full);
            continue;
        }
        try out.append(gpa, full);
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return try gpa.alloc([]u8, 0);
    }
    return try out.toOwnedSlice(gpa);
}

/// Robot paths from `eb --show-config`. A match that names no absolute path
/// is skipped so a later line can still supply them.
pub fn showConfigRobotPaths(gpa: Allocator, text: []const u8) Allocator.Error![][]u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = raw;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const trimmed = trimStart(line);
        if (!std.mem.startsWith(u8, trimmed, "robot-paths")) continue;
        var rest = trimStart(trimmed["robot-paths".len..]);
        if (rest.len == 0 or rest[0] != '(') continue;
        rest = rest[1..];
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse continue;
        if (!configTag(rest[0..close])) continue;
        var value = trimStart(rest[close + 1 ..]);
        if (value.len > 0 and value[0] == '[') {
            const end = std.mem.indexOfScalar(u8, value, ']') orelse continue;
            const mark = std.mem.trim(u8, value[1..end], " \t");
            if (mark.len != 1 or (mark[0] != 'C' and mark[0] != 'D' and mark[0] != 'E' and mark[0] != 'F')) continue;
            value = trimStart(value[end + 1 ..]);
        }
        if (value.len == 0 or value[0] != '=') continue;
        value = trimStart(value[1..]);
        const paths = try splitRobotValue(gpa, value);
        if (paths.len == 0) {
            gpa.free(paths);
            continue;
        }
        return paths;
    }
    return try gpa.alloc([]u8, 0);
}

/// EasyBuild's robot paths in this environment, from `eb --show-config`.
pub fn ebRobotPaths(gpa: Allocator) !RobotPaths {
    const exe = resolveExe(gpa, "eb") catch return error.OutOfMemory;
    const abs = exe orelse {
        return .{ .err = try gpa.dupe(u8, "cannot run eb --show-config: No such file or directory (os error 2)") };
    };
    defer gpa.free(abs);
    const argv = [_][]const u8{ abs, "--show-config" };
    const ran = zc.proc.run(gpa, abs, &argv, currentEnvp(), .{
        .stdout_limit = 16 << 20,
        .stderr_fd = 2,
        .timeout_ms = git_timeout_ms,
        .new_session = true,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const inner = if (err == error.TimedOut) try gpa.dupe(u8, "timed out") else if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run eb --show-config: {s}", .{inner}) };
    };
    defer ran.deinit(gpa);
    if (!(ran.term == .exited and ran.term.exited == 0)) {
        return .{ .err = try gpa.dupe(u8, "eb --show-config failed") };
    }
    const paths = try showConfigRobotPaths(gpa, ran.stdout);
    if (paths.len == 0) {
        gpa.free(paths);
        return .{ .err = try gpa.dupe(u8, "eb --show-config gave no robot path") };
    }
    return .{ .ok = paths };
}

/// `exec shard-paths`.
pub fn shardPaths(gpa: Allocator, matches: []const []const u8, templates: []const []const u8, robot: bool, build_robot: bool, cmd: []const []const u8) u8 {
    return shardPathsInner(gpa, matches, templates, robot, build_robot, cmd) catch oom();
}

fn shardPathsInner(gpa: Allocator, matches: []const []const u8, templates: []const []const u8, robot: bool, build_robot: bool, cmd: []const []const u8) Allocator.Error!u8 {
    var argv: std.ArrayList([]u8) = .empty;
    defer {
        for (argv.items) |a| gpa.free(a);
        argv.deinit(gpa);
    }
    for (cmd) |a| try argv.append(gpa, try gpa.dupe(u8, a));
    const dirs = try shardModuleDirs(gpa, templates, matches, null, envLookup);
    defer {
        for (dirs) |d| gpa.free(d);
        gpa.free(dirs);
    }
    for (dirs) |d| {
        try argv.append(gpa, try gpa.dupe(u8, "--installed-modules-dir"));
        try argv.append(gpa, try gpa.dupe(u8, d));
    }
    if (robot) {
        const exe = resolveExe(gpa, "eb") catch return error.OutOfMemory;
        const abs = exe orelse {
            say("cannot run eb --show-config: No such file or directory (os error 2)");
            return NOT_FOUND;
        };
        defer gpa.free(abs);
        const eb_argv = [_][]const u8{ abs, "--show-config" };
        const ran = zc.proc.run(gpa, abs, &eb_argv, currentEnvp(), .{
            .stdout_limit = 16 << 20,
            .stderr_fd = 2,
            .timeout_ms = git_timeout_ms,
            .new_session = true,
            .exec_error = true,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const inner = if (err == error.TimedOut) try gpa.dupe(u8, "timed out") else if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
            defer gpa.free(inner);
            sayf(gpa, "cannot run eb --show-config: {s}", .{inner});
            return if (err == error.NotFound) NOT_FOUND else if (err == error.TimedOut) FAILED else NOT_EXECUTABLE;
        };
        defer ran.deinit(gpa);
        if (!(ran.term == .exited and ran.term.exited == 0)) {
            say("eb --show-config failed, so the shard plan has no robot paths");
            return switch (ran.term) {
                .exited => |code| code,
                .signaled => FAILED,
            };
        }
        const paths = try showConfigRobotPaths(gpa, ran.stdout);
        defer {
            for (paths) |p| gpa.free(p);
            gpa.free(paths);
        }
        if (paths.len == 0) {
            say("eb --show-config gave no robot path, which the shard plan needs");
            return REFUSED;
        }
        var i = paths.len;
        while (i > 0) {
            i -= 1;
            try argv.append(gpa, try gpa.dupe(u8, "--easyconfigs"));
            try argv.append(gpa, try gpa.dupe(u8, paths[i]));
        }
        if (build_robot) {
            for (paths) |p| {
                try argv.append(gpa, try gpa.dupe(u8, "--build-robot-path"));
                try argv.append(gpa, try gpa.dupe(u8, p));
            }
        }
    }
    var view: std.ArrayList([]const u8) = .empty;
    defer view.deinit(gpa);
    for (argv.items) |a| try view.append(gpa, a);
    return execArgv(gpa, view.items);
}

/// Commits named by `--from-commit` in a build list, each full hash once.
pub fn commitPins(gpa: Allocator, text: []const u8) Allocator.Error!Pins {
    const parsed = try list_mod.parseList(gpa, text);
    const lines = switch (parsed) {
        .err => |m| return .{ .err = m },
        .ok => |l| l,
    };
    defer list_mod.freeLines(gpa, lines);
    var pins: std.ArrayList([]u8) = .empty;
    errdefer {
        for (pins.items) |p| gpa.free(p);
        pins.deinit(gpa);
    }
    for (lines) |line| {
        var wi: usize = 0;
        while (wi < line.args.len) : (wi += 1) {
            const w = line.args[wi];
            const value: []const u8 = if (std.mem.eql(u8, w, "--from-commit")) blk: {
                if (wi + 1 < line.args.len) {
                    wi += 1;
                    break :blk line.args[wi];
                }
                break :blk "";
            } else if (std.mem.startsWith(u8, w, "--from-commit="))
                w["--from-commit=".len..]
            else
                continue;
            if (value.len != 40 or !allHex(value)) {
                for (pins.items) |p| gpa.free(p);
                pins.deinit(gpa);
                return .{ .err = try std.fmt.allocPrint(gpa, "{s}: --from-commit needs a full 40-digit commit, not `{s}`", .{ line.easyconfig, value }) };
            }
            const lower = try gpa.alloc(u8, value.len);
            for (value, 0..) |b, i| lower[i] = std.ascii.toLower(b);
            var seen = false;
            for (pins.items) |p| if (std.mem.eql(u8, p, lower)) {
                seen = true;
                break;
            };
            if (seen) {
                gpa.free(lower);
                continue;
            }
            try pins.append(gpa, lower);
        }
    }
    if (pins.items.len == 0) {
        pins.deinit(gpa);
        return .{ .ok = try gpa.alloc([]u8, 0) };
    }
    return .{ .ok = try pins.toOwnedSlice(gpa) };
}

/// `exec commit-pins`.
pub fn commitPinsStep(gpa: Allocator, git_program: []const u8, repo: []const u8, url: []const u8, fallbacks: []const []const u8, branch: []const u8, list_path: []const u8, cmd: []const []const u8) u8 {
    return commitPinsStepInner(gpa, git_program, repo, url, fallbacks, branch, list_path, cmd) catch oom();
}

fn commitPinsStepInner(gpa: Allocator, git_program: []const u8, repo: []const u8, url: []const u8, fallbacks: []const []const u8, branch: []const u8, list_path: []const u8, cmd: []const []const u8) Allocator.Error!u8 {
    if (!std.fs.path.isAbsolute(git_program)) {
        sayf(gpa, "--git {s}: not an absolute path; no program is looked up on PATH", .{git_program});
        return REFUSED;
    }
    const text = eb.readTextFile(gpa, list_path, 64 << 20) catch |err| {
        const inner = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => "stream did not contain valid UTF-8",
            error.StreamTooLong => "file is too large",
            else => |e| {
                const msg = try eb.formatOsError(gpa, e);
                defer gpa.free(msg);
                sayf(gpa, "cannot read {s}: {s}", .{ list_path, msg });
                return FAILED;
            },
        };
        sayf(gpa, "cannot read {s}: {s}", .{ list_path, inner });
        return FAILED;
    };
    defer gpa.free(text);
    const pins = switch (try commitPins(gpa, text)) {
        .err => |e| {
            defer gpa.free(e);
            sayf(gpa, "{s}: {s}", .{ list_path, e });
            return REFUSED;
        },
        .ok => |p| p,
    };
    defer {
        for (pins) |p| gpa.free(p);
        gpa.free(pins);
    }
    if (pins.len != 0) {
        if (!gitPositional(url) or !gitPositional(repo) or !gitPositional(branch)) {
            say("commit-pins: url, repo and branch must be non-empty and must not start with '-'");
            return REFUSED;
        }
        for (fallbacks) |fb| {
            if (!gitPositional(fb)) {
                say("commit-pins: a fallback url must be non-empty and must not start with '-'");
                return REFUSED;
            }
        }
        if (std.fs.path.dirname(repo)) |parent| {
            if (parent.len > 0) {
                const kind = parentKind(parent) catch |err| {
                    const inner = try eb.formatOsError(gpa, err);
                    defer gpa.free(inner);
                    sayf(gpa, "cannot create {s}: {s}", .{ parent, inner });
                    return FAILED;
                };
                switch (kind) {
                    .dir => {},
                    .missing => mkdirAll(parent, 0o755) catch |err| {
                        const inner = try eb.formatOsError(gpa, err);
                        defer gpa.free(inner);
                        sayf(gpa, "cannot create {s}: {s}", .{ parent, inner });
                        return FAILED;
                    },
                    .other => {
                        sayf(gpa, "refusing to create {s}: the parent is not a directory", .{repo});
                        return REFUSED;
                    },
                }
            }
        }
        const lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{repo});
        defer gpa.free(lock_path);
        const lock_fd = eb.openLock(lock_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .NOFOLLOW = true,
        }, 0o666) catch |err| {
            const inner = try eb.formatOsError(gpa, err);
            defer gpa.free(inner);
            sayf(gpa, "cannot open {s}: {s}", .{ lock_path, inner });
            return FAILED;
        };
        defer sys.close(lock_fd);
        var waited: u64 = 0;
        while (true) {
            const rc = linux.flock(lock_fd, @as(i32, std.posix.LOCK.EX | std.posix.LOCK.NB));
            switch (linux.errno(rc)) {
                .SUCCESS => break,
                .AGAIN => {
                    if (waited >= git_timeout_ms) {
                        sayf(gpa, "cannot lock {s}: timed out", .{lock_path});
                        return FAILED;
                    }
                    var ts = linux.timespec{ .sec = 0, .nsec = 50_000_000 };
                    _ = linux.nanosleep(&ts, null);
                    waited += 50;
                },
                .INTR => continue,
                else => |e| {
                    const inner = try eb.formatErrno(gpa, e);
                    defer gpa.free(inner);
                    sayf(gpa, "cannot lock {s}: {s}", .{ lock_path, inner });
                    return FAILED;
                },
            }
        }
        const repo_st = fsx.statAt(fsx.cwd, repo, false) catch |err| switch (err) {
            error.NotFound => null,
            else => |e| {
                const inner = try eb.formatOsError(gpa, e);
                defer gpa.free(inner);
                sayf(gpa, "cannot read {s}: {s}", .{ repo, inner });
                return FAILED;
            },
        };
        var need_clone = true;
        if (repo_st) |st| {
            if (st.isLink()) {
                sayf(gpa, "refusing to use {s}: it is a symbolic link", .{repo});
                return REFUSED;
            }
            if (!st.isDir()) {
                sayf(gpa, "refusing to use {s}: it is not a directory", .{repo});
                return FAILED;
            }
            switch (try gitBare(gpa, git_program, repo)) {
                .yes => need_clone = false,
                .no => {
                    eb.removeTree(gpa, repo);
                    need_clone = true;
                },
                .fail => |m| {
                    defer gpa.free(m);
                    say(m);
                    return FAILED;
                },
            }
        }
        if (need_clone) {
            switch (try gitClone(gpa, git_program, branch, url, repo)) {
                .ok => |o| gpa.free(o),
                .miss => {
                    sayf(gpa, "git cannot clone {s} into {s}", .{ url, repo });
                    return FAILED;
                },
                .fail => |m| {
                    defer gpa.free(m);
                    say(m);
                    return FAILED;
                },
            }
        }
        var fetched: usize = 0;
        for (pins) |pin| {
            switch (try gitCat(gpa, git_program, repo, pin)) {
                .ok => |o| {
                    gpa.free(o);
                    continue;
                },
                .fail => |m| {
                    defer gpa.free(m);
                    say(m);
                    return FAILED;
                },
                .miss => {},
            }
            var got = false;
            switch (try gitFetch(gpa, git_program, repo, url, pin)) {
                .ok => |o| {
                    gpa.free(o);
                    got = true;
                },
                .miss => {},
                .fail => |m| {
                    defer gpa.free(m);
                    say(m);
                    return FAILED;
                },
            }
            if (!got) {
                for (fallbacks) |fb| {
                    switch (try gitFetch(gpa, git_program, repo, fb, pin)) {
                        .ok => |o| {
                            gpa.free(o);
                            got = true;
                            break;
                        },
                        .miss => {},
                        .fail => |m| {
                            defer gpa.free(m);
                            say(m);
                            return FAILED;
                        },
                    }
                }
            }
            if (!got) {
                sayf(gpa, "no remote gives commit {s} to {s}", .{ pin, repo });
                return FAILED;
            }
            fetched += 1;
        }
        sayf(gpa, "{s} holds the {d} pinned commits; {d} fetched", .{ repo, pins.len, fetched });
    }
    return execArgv(gpa, cmd);
}

const GitOutcome = union(enum) { ok: []u8, miss: void, fail: []u8 };

fn gitRun(gpa: Allocator, program: []const u8, argv: []const []const u8) Allocator.Error!GitOutcome {
    var b = zc.env.Builder.init(gpa);
    defer b.deinit();
    const path = envSpan("PATH") orelse "/usr/bin:/bin";
    try b.set("PATH", path);
    try b.set("GIT_CONFIG_NOSYSTEM", "1");
    try b.set("GIT_CONFIG_GLOBAL", "/dev/null");
    try b.set("GIT_TERMINAL_PROMPT", "0");
    try b.set("LC_ALL", "C");
    try b.set("GIT_NO_REPLACE_OBJECTS", "1");
    // Transport lockdown stays in the environment so the argv the step
    // records is the clone/fetch/cat-file line, not a string of -c flags.
    try b.set("GIT_CONFIG_COUNT", "2");
    try b.set("GIT_CONFIG_KEY_0", "protocol.file.allow");
    try b.set("GIT_CONFIG_VALUE_0", "user");
    try b.set("GIT_CONFIG_KEY_1", "protocol.ext.allow");
    try b.set("GIT_CONFIG_VALUE_1", "never");
    const envp = b.envp() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .fail = try gpa.dupe(u8, "git environment is not usable") },
    };
    const ran = zc.proc.run(gpa, program, argv, envp, .{
        .stdout_limit = 1 << 20,
        .stderr_limit = 1 << 20,
        .timeout_ms = git_timeout_ms,
        .new_session = true,
        .exec_error = true,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.TimedOut) return .{ .fail = try gpa.dupe(u8, "git timed out") };
        const inner = if (asSys(err)) |e| try eb.formatOsError(gpa, e) else try gpa.dupe(u8, @errorName(err));
        defer gpa.free(inner);
        return .{ .fail = try std.fmt.allocPrint(gpa, "cannot run git: {s}", .{inner}) };
    };
    defer ran.deinit(gpa);
    if (ran.term == .exited and ran.term.exited == 0) return .{ .ok = try gpa.dupe(u8, ran.stdout) };
    return .miss;
}

fn gitClone(gpa: Allocator, program: []const u8, branch: []const u8, url: []const u8, dest: []const u8) Allocator.Error!GitOutcome {
    const argv = [_][]const u8{
        program, "clone", "--bare", "--filter=blob:none", "--depth=1", "--single-branch", "--branch", branch, url, dest,
    };
    return gitRun(gpa, program, &argv);
}

fn gitFetch(gpa: Allocator, program: []const u8, repo: []const u8, url: []const u8, pin: []const u8) Allocator.Error!GitOutcome {
    const argv = [_][]const u8{ program, "-C", repo, "fetch", "--filter=blob:none", "--depth=1", "--no-tags", url, pin };
    return gitRun(gpa, program, &argv);
}

fn gitCat(gpa: Allocator, program: []const u8, repo: []const u8, pin: []const u8) Allocator.Error!GitOutcome {
    const object = try std.fmt.allocPrint(gpa, "{s}^{{commit}}", .{pin});
    defer gpa.free(object);
    const argv = [_][]const u8{ program, "-C", repo, "cat-file", "-e", object };
    return gitRun(gpa, program, &argv);
}

const Bare = union(enum) { yes, no, fail: []u8 };

fn gitBare(gpa: Allocator, program: []const u8, repo: []const u8) Allocator.Error!Bare {
    const argv = [_][]const u8{ program, "-C", repo, "rev-parse", "--is-bare-repository" };
    switch (try gitRun(gpa, program, &argv)) {
        .ok => |o| {
            defer gpa.free(o);
            return if (std.mem.eql(u8, trimAscii(o), "true")) .yes else .no;
        },
        .miss => return .no,
        .fail => |m| return .{ .fail = m },
    }
}

/// `args` is `argv` after the program name. A leading `exec` is accepted.
pub fn dispatch(gpa: Allocator, args: []const []const u8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var i: usize = 0;
    if (args.len > 0 and std.mem.eql(u8, args[0], "exec")) i = 1;
    if (i >= args.len) {
        say("exec: missing subcommand");
        return USAGE;
    }
    const sub = args[i];
    i += 1;
    const rest = args[i..];
    if (std.mem.eql(u8, sub, "clean-trees")) {
        if (rest.len != 0) return usageSub(gpa, sub, "takes no arguments");
        return cleanTrees(gpa);
    }
    if (std.mem.eql(u8, sub, "log-dir")) {
        if (rest.len != 1) return usageSub(gpa, sub, "needs DIR");
        return logDir(gpa, rest[0]);
    }
    if (std.mem.eql(u8, sub, "env-dump")) {
        if (rest.len != 1) return usageSub(gpa, sub, "needs FILE");
        return envDump(gpa, rest[0]);
    }
    if (std.mem.eql(u8, sub, "rebuild")) return dispatchRebuild(gpa, arena, rest);
    if (std.mem.eql(u8, sub, "job-dir")) return dispatchJobDir(gpa, rest);
    if (std.mem.eql(u8, sub, "commit-pins")) return dispatchCommitPins(gpa, arena, rest);
    if (std.mem.eql(u8, sub, "shard-paths")) return dispatchShard(gpa, arena, rest);
    if (std.mem.eql(u8, sub, "modules")) return dispatchTrailing(gpa, "modules", rest, modules);
    if (std.mem.eql(u8, sub, "cache-finalize")) return dispatchTrailing(gpa, "cache-finalize", rest, cacheFinalize);
    if (std.mem.eql(u8, sub, "capture")) return dispatchCapture(gpa, rest);
    if (std.mem.eql(u8, sub, "clear-locks")) return dispatchClearLocks(gpa, arena, rest);
    sayf(gpa, "exec: unknown subcommand {s}", .{sub});
    return USAGE;
}

fn usageSub(gpa: Allocator, sub: []const u8, why: []const u8) u8 {
    sayf(gpa, "exec {s}: {s}", .{ sub, why });
    return USAGE;
}

fn dispatchTrailing(gpa: Allocator, name: []const u8, rest: []const []const u8, func: *const fn (Allocator, []const []const u8) u8) u8 {
    const cmd = splitDoubleDash(rest) orelse return usageSub(gpa, name, "missing command after --");
    return func(gpa, cmd);
}

fn dispatchJobDir(gpa: Allocator, rest: []const []const u8) u8 {
    var is_resume = false;
    var i: usize = 0;
    while (i < rest.len and !std.mem.eql(u8, rest[i], "--")) : (i += 1) {
        if (std.mem.eql(u8, rest[i], "--resume")) is_resume = true else return usageSub(gpa, "job-dir", "unknown argument");
    }
    if (i >= rest.len) return usageSub(gpa, "job-dir", "missing command after --");
    return jobDir(gpa, is_resume, rest[i + 1 ..]);
}

fn dispatchCapture(gpa: Allocator, rest: []const []const u8) u8 {
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "--")) return usageSub(gpa, "capture", "needs FILE");
    const cmd = splitDoubleDash(rest[1..]) orelse return usageSub(gpa, "capture", "missing command after --");
    return capture(gpa, rest[0], cmd);
}

fn dispatchRebuild(gpa: Allocator, arena: Allocator, rest: []const []const u8) u8 {
    var module: ?[]const u8 = null;
    var mode_file: ?[]const u8 = null;
    var roots = false;
    var staged_n: ?usize = null;
    const cmd = flagsUntilDash(rest) orelse return usageSub(gpa, "rebuild", "missing command after --");
    var i: usize = 0;
    while (i < cmd.flags.len) : (i += 1) {
        const a = cmd.flags[i];
        if (std.mem.eql(u8, a, "--roots-from-env")) {
            roots = true;
        } else if (flagIs(a, "--module")) |v| {
            module = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "rebuild", "--module needs a value");
        } else if (flagIs(a, "--mode-file")) |v| {
            mode_file = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "rebuild", "--mode-file needs a value");
        } else if (flagIs(a, "--staged")) |v| {
            const raw = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "rebuild", "--staged needs a value");
            staged_n = std.fmt.parseInt(usize, raw, 10) catch return usageSub(gpa, "rebuild", "--staged is not a number");
        } else return usageSub(gpa, "rebuild", "unknown argument");
    }
    const module_v = module orelse return usageSub(gpa, "rebuild", "--module is required");
    const mode_v = mode_file orelse return usageSub(gpa, "rebuild", "--mode-file is required");
    const n = staged_n orelse return usageSub(gpa, "rebuild", "--staged is required");
    if (n > cmd.argv.len) {
        sayf(gpa, "exec rebuild: --staged {d} is more than the {d} words given", .{ n, cmd.argv.len });
        return SOFTWARE;
    }
    _ = arena;
    return rebuild(gpa, module_v, roots, mode_v, cmd.argv[0..n], cmd.argv[n..]);
}

fn dispatchCommitPins(gpa: Allocator, arena: Allocator, rest: []const []const u8) u8 {
    const cmd = flagsUntilDash(rest) orelse return usageSub(gpa, "commit-pins", "missing command after --");
    var git_p: ?[]const u8 = null;
    var repo: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var list_p: ?[]const u8 = null;
    var fallbacks: std.ArrayList([]const u8) = .empty;
    defer fallbacks.deinit(arena);
    var i: usize = 0;
    while (i < cmd.flags.len) : (i += 1) {
        const a = cmd.flags[i];
        if (flagIs(a, "--git")) |v| {
            git_p = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--git needs a value");
        } else if (flagIs(a, "--repo")) |v| {
            repo = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--repo needs a value");
        } else if (flagIs(a, "--url")) |v| {
            url = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--url needs a value");
        } else if (flagIs(a, "--branch")) |v| {
            branch = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--branch needs a value");
        } else if (flagIs(a, "--list")) |v| {
            list_p = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--list needs a value");
        } else if (flagIs(a, "--fallback-url")) |v| {
            const one = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "commit-pins", "--fallback-url needs a value");
            fallbacks.append(arena, one) catch return oom();
        } else return usageSub(gpa, "commit-pins", "unknown argument");
    }
    const git_v = git_p orelse return usageSub(gpa, "commit-pins", "--git is required");
    const repo_v = repo orelse return usageSub(gpa, "commit-pins", "--repo is required");
    const url_v = url orelse return usageSub(gpa, "commit-pins", "--url is required");
    const branch_v = branch orelse return usageSub(gpa, "commit-pins", "--branch is required");
    const list_v = list_p orelse return usageSub(gpa, "commit-pins", "--list is required");
    return commitPinsStep(gpa, git_v, repo_v, url_v, fallbacks.items, branch_v, list_v, cmd.argv);
}

fn dispatchShard(gpa: Allocator, arena: Allocator, rest: []const []const u8) u8 {
    const cmd = flagsUntilDash(rest) orelse return usageSub(gpa, "shard-paths", "missing command after --");
    var matches: std.ArrayList([]const u8) = .empty;
    var templates: std.ArrayList([]const u8) = .empty;
    defer matches.deinit(arena);
    defer templates.deinit(arena);
    var robot = false;
    var build_robot = false;
    var i: usize = 0;
    while (i < cmd.flags.len) : (i += 1) {
        const a = cmd.flags[i];
        if (std.mem.eql(u8, a, "--robot-paths")) {
            robot = true;
        } else if (std.mem.eql(u8, a, "--build-robot-paths")) {
            build_robot = true;
        } else if (flagIs(a, "--modulepath-match")) |v| {
            const one = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "shard-paths", "--modulepath-match needs a value");
            matches.append(arena, one) catch return oom();
        } else if (flagIs(a, "--module-dir")) |v| {
            const one = v orelse consume(cmd.flags, &i) orelse return usageSub(gpa, "shard-paths", "--module-dir needs a value");
            templates.append(arena, one) catch return oom();
        } else return usageSub(gpa, "shard-paths", "unknown argument");
    }
    if (build_robot and !robot) return usageSub(gpa, "shard-paths", "--build-robot-paths requires --robot-paths");
    return shardPaths(gpa, matches.items, templates.items, robot, build_robot, cmd.argv);
}

fn dispatchClearLocks(gpa: Allocator, arena: Allocator, rest: []const []const u8) u8 {
    var site_prefix: ?[]const u8 = null;
    var squeue: ?[]const u8 = null;
    var require_clear = false;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(arena);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) break;
        if (flagIs(a, "--site-prefix")) |v| {
            site_prefix = v orelse consume(rest, &i) orelse return usageSub(gpa, "clear-locks", "--site-prefix needs a value");
        } else if (flagIs(a, "--squeue")) |v| {
            squeue = v orelse consume(rest, &i) orelse return usageSub(gpa, "clear-locks", "--squeue needs a value");
        } else if (std.mem.eql(u8, a, "--require-clear")) {
            require_clear = true;
        } else if (flagIs(a, "--job-name")) |v| {
            const one = v orelse consume(rest, &i) orelse return usageSub(gpa, "clear-locks", "--job-name needs a value");
            if (one.len == 0 or trimAscii(one).len != one.len) return usageSub(gpa, "clear-locks", "--job-name needs a nonempty name without surrounding whitespace");
            names.append(arena, one) catch return oom();
        } else return usageSub(gpa, "clear-locks", "unknown argument");
    }
    const sq = squeue orelse return usageSub(gpa, "clear-locks", "--squeue is required");
    if (names.items.len == 0) return usageSub(gpa, "clear-locks", "--job-name is required");
    return clearLocks(gpa, site_prefix, .{ .squeue = sq, .names = names.items, .require_clear = require_clear });
}

const Dash = struct { flags: []const []const u8, argv: []const []const u8 };

fn flagsUntilDash(rest: []const []const u8) ?Dash {
    for (rest, 0..) |a, i| if (std.mem.eql(u8, a, "--")) return .{ .flags = rest[0..i], .argv = rest[i + 1 ..] };
    return null;
}

fn splitDoubleDash(rest: []const []const u8) ?[]const []const u8 {
    if (rest.len == 0 or !std.mem.eql(u8, rest[0], "--")) return null;
    return rest[1..];
}

fn flagIs(arg: []const u8, name: []const u8) ?(?[]const u8) {
    if (std.mem.eql(u8, arg, name)) return @as(?[]const u8, null);
    if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') {
        const value: ?[]const u8 = arg[name.len + 1 ..];
        return value;
    }
    return null;
}

fn consume(args: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= args.len) return null;
    i.* += 1;
    return args[i.*];
}

fn listHas(list: []const []const u8, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn allUpper(s: []const u8) bool {
    for (s) |b| if (b < 'A' or b > 'Z') return false;
    return true;
}

fn configTag(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| if (!((b >= 'A' and b <= 'Z') or b == '_')) return false;
    return true;
}

fn splitRobotValue(gpa: Allocator, value: []const u8) Allocator.Error![][]u8 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "None")) return try gpa.alloc([]u8, 0);
    var body = trimmed;
    if (body.len >= 2 and body[0] == '[' and body[body.len - 1] == ']') body = body[1 .. body.len - 1];
    const sep: u8 = if (std.mem.indexOfScalar(u8, body, ':') != null) ':' else ',';
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    var parts = std.mem.splitScalar(u8, body, sep);
    while (parts.next()) |part| {
        const p = std.mem.trim(u8, part, " \t[]'\"");
        if (p.len == 0 or std.mem.eql(u8, p, "None")) continue;
        if (p[0] != '/') continue;
        try out.append(gpa, try gpa.dupe(u8, p));
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return try gpa.alloc([]u8, 0);
    }
    return try out.toOwnedSlice(gpa);
}

const KeptEnv = struct { name: []u8, value: ?[]u8 };

fn keptDrift(gpa: Allocator, kept: []const KeptEnv, which: []const u8) Allocator.Error!?[]u8 {
    for (kept) |k| {
        const now = try envCopy(gpa, k.name);
        defer if (now) |n| gpa.free(n);
        const now_nz: ?[]const u8 = if (now) |n| (if (n.len == 0) null else n) else null;
        const changed = if (k.value) |before|
            now_nz == null or !std.mem.eql(u8, now_nz.?, before)
        else
            now_nz != null;
        if (changed) return try std.fmt.allocPrint(gpa, "module load {s} changed {s}, which the target's keep_env keeps", .{ which, k.name });
    }
    return null;
}

fn onePathSegment(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    return std.mem.indexOfAny(u8, s, "/\\") == null;
}

fn decimalSegment(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (ch < '0' or ch > '9') return false;
    return true;
}

fn gitPositional(s: []const u8) bool {
    return s.len != 0 and s[0] != '-';
}

const ParentKind = enum { missing, dir, other };

fn parentKind(path: []const u8) sys.Error!ParentKind {
    const st = fsx.statAt(fsx.cwd, path, false) catch |err| switch (err) {
        error.NotFound => return .missing,
        else => |e| return e,
    };
    if (st.isLink() or !st.isDir()) return .other;
    return .dir;
}

fn allHex(s: []const u8) bool {
    for (s) |b| if (!std.ascii.isHex(b)) return false;
    return true;
}

fn isFile(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isReg();
}

fn envSpan(name: []const u8) ?[]const u8 {
    var buf: [512:0]u8 = undefined;
    if (name.len >= buf.len or std.mem.indexOfScalar(u8, name, 0) != null) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const p = c.getenv(&buf) orelse return null;
    return std.mem.span(p);
}

fn envCopy(gpa: Allocator, name: []const u8) Allocator.Error!?[]u8 {
    const s = envSpan(name) orelse return null;
    return try gpa.dupe(u8, s);
}

fn setEnv(gpa: Allocator, name: []const u8, value: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, 0) != null or std.mem.indexOfScalar(u8, value, 0) != null) return false;
    const nz = gpa.dupeSentinel(u8, name, 0) catch return false;
    defer gpa.free(nz);
    const vz = gpa.dupeSentinel(u8, value, 0) catch return false;
    defer gpa.free(vz);
    return c.setenv(nz.ptr, vz.ptr, 1) == 0;
}

fn unsetEnv(gpa: Allocator, name: []const u8) void {
    const nz = gpa.dupeSentinel(u8, name, 0) catch {
        return;
    };
    defer gpa.free(nz);
    _ = c.unsetenv(nz.ptr);
}

fn replaceAll(gpa: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) Allocator.Error![]u8 {
    if (needle.len == 0) return try gpa.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        try out.appendSlice(gpa, haystack[pos..idx]);
        try out.appendSlice(gpa, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(gpa, haystack[pos..]);
    return try out.toOwnedSlice(gpa);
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
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zbuf, path);
    _ = sys.call(linux.mkdirat, .{ fsx.cwd, z.ptr, mode }) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
}

fn asSys(err: zc.proc.Error) ?sys.Error {
    return switch (err) {
        error.OutOfMemory, error.StreamTooLong, error.TimedOut, error.Canceled, error.NotAbsolute => null,
        else => |e| e,
    };
}

fn statusText(gpa: Allocator, term: zc.proc.Term) Allocator.Error![]u8 {
    return switch (term) {
        .exited => |code| try std.fmt.allocPrint(gpa, "exit status: {d}", .{code}),
        .signaled => |sig| try std.fmt.allocPrint(gpa, "signal: {d}", .{sig}),
    };
}

fn trimAscii(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and isAsciiWs(s[a])) a += 1;
    while (b > a and isAsciiWs(s[b - 1])) b -= 1;
    return s[a..b];
}

fn trimStart(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r')) i += 1;
    return s[i..];
}

fn isAsciiWs(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

fn freeStrs(gpa: Allocator, rows: [][]u8) void {
    for (rows) |r| gpa.free(r);
    gpa.free(rows);
}

const PairEnv = struct {
    pairs: []const struct { []const u8, []const u8 },
    fn get(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const PairEnv = @ptrCast(@alignCast(ctx));
        for (self.pairs) |p| if (std.mem.eql(u8, p[0], name)) return p[1];
        return null;
    }
};

test "easybuild roots follow easybuild precedence" {
    const gpa = std.testing.allocator;
    const base_pairs = [_]struct { []const u8, []const u8 }{
        .{ "EASYBUILD_INSTALLPATH", "/eessi/zen4" },
    };
    var base = PairEnv{ .pairs = &base_pairs };
    switch (try easybuildRoots(gpa, &base, PairEnv.get)) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |r| {
            defer gpa.free(r.software);
            defer gpa.free(r.modules);
            try std.testing.expectEqualStrings("/eessi/zen4/software", r.software);
            try std.testing.expectEqualStrings("/eessi/zen4/modules", r.modules);
        },
    }
    const split_pairs = [_]struct { []const u8, []const u8 }{
        .{ "EASYBUILD_INSTALLPATH", "/eessi/zen4" },
        .{ "EASYBUILD_INSTALLPATH_SOFTWARE", "/split/sw" },
        .{ "EASYBUILD_INSTALLPATH_MODULES", "" },
    };
    var split = PairEnv{ .pairs = &split_pairs };
    switch (try easybuildRoots(gpa, &split, PairEnv.get)) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |r| {
            defer gpa.free(r.software);
            defer gpa.free(r.modules);
            try std.testing.expectEqualStrings("/split/sw", r.software);
            try std.testing.expectEqualStrings("/eessi/zen4/modules", r.modules);
        },
    }
    const none_pairs = [_]struct { []const u8, []const u8 }{
        .{ "EASYBUILD_INSTALLPATH_SOFTWARE", "/split/sw" },
    };
    var none = PairEnv{ .pairs = &none_pairs };
    switch (try easybuildRoots(gpa, &none, PairEnv.get)) {
        .ok => |r| {
            gpa.free(r.software);
            gpa.free(r.modules);
            return error.Unexpected;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "neither EASYBUILD_INSTALLPATH_MODULES nor EASYBUILD_INSTALLPATH") != null);
        },
    }
    const rel_pairs = [_]struct { []const u8, []const u8 }{
        .{ "EASYBUILD_INSTALLPATH", "eessi" },
    };
    var rel = PairEnv{ .pairs = &rel_pairs };
    switch (try easybuildRoots(gpa, &rel, PairEnv.get)) {
        .ok => |r| {
            gpa.free(r.software);
            gpa.free(r.modules);
            return error.Unexpected;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "eessi/software is not an absolute path") != null);
        },
    }
}

test "commit pins are full commits each once" {
    const gpa = std.testing.allocator;
    const a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const b = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
    const list = try std.fmt.allocPrint(gpa, "# --from-commit=zz\nFoo-1.eb --from-commit={s}\nBar-1.eb --from-commit {s} --rebuild\nBaz-1.eb --from-commit={s}\nQux-1.eb\n", .{ a, b, a });
    defer gpa.free(list);
    switch (try commitPins(gpa, list)) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |pins| {
            defer freeStrs(gpa, pins);
            try std.testing.expectEqual(@as(usize, 2), pins.len);
            try std.testing.expectEqualStrings(a, pins[0]);
            try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", pins[1]);
        },
    }
    switch (try commitPins(gpa, "Foo-1.eb --from-commit=abc123\n")) {
        .ok => |pins| {
            freeStrs(gpa, pins);
            return error.Unexpected;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "needs a full 40-digit commit, not `abc123`") != null);
        },
    }
    switch (try commitPins(gpa, "Foo-1.eb --from-commit\n")) {
        .ok => |pins| {
            freeStrs(gpa, pins);
            return error.Unexpected;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "not ``") != null);
        },
    }
}

test "a template names its variables or nothing" {
    const gpa = std.testing.allocator;
    const Var = struct {
        fn get(_: ?*anyopaque, k: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, k, "A")) return "/a";
            if (std.mem.eql(u8, k, "E")) return "";
            return null;
        }
    };
    const a = (try expandVars(gpa, "${A}/modules/all", null, Var.get)).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/a/modules/all", a);
    try std.testing.expect((try expandVars(gpa, "${E}/x", null, Var.get)) == null);
    try std.testing.expect((try expandVars(gpa, "${U}/x", null, Var.get)) == null);
    try std.testing.expect((try expandVars(gpa, "${A", null, Var.get)) == null);
    const plain = (try expandVars(gpa, "/plain", null, Var.get)).?;
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("/plain", plain);
}

test "the robot paths line of show config reads in order" {
    const gpa = std.testing.allocator;
    const text = "#\n# Current EasyBuild configuration\n#\nbuildpath      (E) = /tmp\nrobot-paths    (E) = /a/easyconfigs, /b ,/c\nrobot-paths-x (D) = /no\n";
    const paths = try showConfigRobotPaths(gpa, text);
    defer freeStrs(gpa, paths);
    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("/a/easyconfigs", paths[0]);
    try std.testing.expectEqualStrings("/b", paths[1]);
    try std.testing.expectEqualStrings("/c", paths[2]);
    const lower = try showConfigRobotPaths(gpa, "robot-paths (e) = /a\n");
    defer gpa.free(lower);
    try std.testing.expectEqual(@as(usize, 0), lower.len);
    const empty = try showConfigRobotPaths(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "module trees come from templates and matching modulepath entries" {
    const gpa = std.testing.allocator;
    var rnd: [4]u8 = undefined;
    _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 }) catch {};
    const root = try std.fmt.allocPrint(gpa, "/tmp/eb-pipeline-exec-shard-{d}-{x:0>8}", .{ linux.getpid(), std.mem.readInt(u32, &rnd, .little) });
    defer gpa.free(root);
    defer eb.removeTree(gpa, root);
    mkdirAll(root, 0o755) catch return error.Unexpected;
    const rels = [_][]const u8{
        "sw/modules/all",
        "x/2026.06/zen4/modules/all",
        "y/2026.06/a100/modules/all",
        "z/2025/modules/all",
    };
    for (rels) |rel| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, rel });
        defer gpa.free(p);
        mkdirAll(p, 0o755) catch return error.Unexpected;
    }
    const mp = try std.fmt.allocPrint(gpa, "{s}/x/2026.06/zen4/modules/all:{s}/y/2026.06/a100/modules:{s}/z/2025/modules/all:{s}/gone/2026.06/q/modules", .{ root, root, root, root });
    defer gpa.free(mp);
    const sw = try std.fmt.allocPrint(gpa, "{s}/sw", .{root});
    defer gpa.free(sw);
    const Env = struct {
        mp: []const u8,
        sw: []const u8,
        fn get(ctx: ?*anyopaque, k: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, k, "MODULEPATH")) return self.mp;
            if (std.mem.eql(u8, k, "SW")) return self.sw;
            return null;
        }
    };
    var env = Env{ .mp = mp, .sw = sw };
    const templates = [_][]const u8{ "${SW}/modules/all", "${UNSET}/modules/all", "${SW}/modules" };
    const matches = [_][]const u8{ "*/2026.06/*/modules/all", "*/2026.06/*/modules" };
    const dirs = try shardModuleDirs(gpa, &templates, &matches, &env, Env.get);
    defer freeStrs(gpa, dirs);
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    const e0 = try std.fmt.allocPrint(gpa, "{s}/sw/modules/all", .{root});
    defer gpa.free(e0);
    const e1 = try std.fmt.allocPrint(gpa, "{s}/x/2026.06/zen4/modules/all", .{root});
    defer gpa.free(e1);
    const e2 = try std.fmt.allocPrint(gpa, "{s}/y/2026.06/a100/modules/all", .{root});
    defer gpa.free(e2);
    try std.testing.expectEqualStrings(e0, dirs[0]);
    try std.testing.expectEqualStrings(e1, dirs[1]);
    try std.testing.expectEqualStrings(e2, dirs[2]);
}

test "a job dir with an unknown user is refused not left empty" {
    const gpa = std.testing.allocator;
    const a = (try fillJobDir(gpa, "/s/{user}/{job}", "7", "ann")).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/s/ann/7", a);
    try std.testing.expect((try fillJobDir(gpa, "/s/{user}/{job}", "7", null)) == null);
    const b = (try fillJobDir(gpa, "/s/{job}", "7", null)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("/s/7", b);
}

test "lmod json with an empty unset object" {
    const gpa = std.testing.allocator;
    switch (try parseLmodJson(gpa, "{\"alias\":{},\"_mlstatus\":true,\"unset\":{},\"env\":{\"A\":\"1\"}}")) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |c0| {
            defer c0.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 1), c0.env.len);
            try std.testing.expectEqualStrings("A", c0.env[0].name);
            try std.testing.expectEqualStrings("1", c0.env[0].value);
            try std.testing.expectEqual(@as(usize, 0), c0.unset.len);
        },
    }
}

test "lmod json with an unset array" {
    const gpa = std.testing.allocator;
    switch (try parseLmodJson(gpa, "{\"_mlstatus\":true,\"unset\":[\"B\",\"C\"],\"env\":{}}")) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |c0| {
            defer c0.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 2), c0.unset.len);
            try std.testing.expectEqualStrings("B", c0.unset[0]);
            try std.testing.expectEqualStrings("C", c0.unset[1]);
        },
    }
}

test "lmod json failure and garbage are errors" {
    const gpa = std.testing.allocator;
    switch (try parseLmodJson(gpa, "{\"_mlstatus\":false}")) {
        .ok => |c0| {
            c0.deinit(gpa);
            return error.Unexpected;
        },
        .err => |e| gpa.free(e),
    }
    switch (try parseLmodJson(gpa, "Lmod has detected the following error")) {
        .ok => |c0| {
            c0.deinit(gpa);
            return error.Unexpected;
        },
        .err => |e| gpa.free(e),
    }
}

test "physical keeps missing components" {
    const gpa = std.testing.allocator;
    var rnd: [4]u8 = undefined;
    _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 }) catch {};
    const root = try std.fmt.allocPrint(gpa, "/tmp/eb-pipeline-exec-phys-{d}-{x:0>8}", .{ linux.getpid(), std.mem.readInt(u32, &rnd, .little) });
    defer gpa.free(root);
    defer eb.removeTree(gpa, root);
    mkdirAll(root, 0o755) catch return error.Unexpected;
    const real = try std.fmt.allocPrint(gpa, "{s}/real", .{root});
    defer gpa.free(real);
    mkdirAll(real, 0o755) catch return error.Unexpected;
    const link = try std.fmt.allocPrint(gpa, "{s}/link", .{root});
    defer gpa.free(link);
    var rz: [sys.path_max:0]u8 = undefined;
    var lz: [sys.path_max:0]u8 = undefined;
    const rt = try sys.z(&rz, real);
    const lt = try sys.z(&lz, link);
    _ = sys.call(linux.symlinkat, .{ rt.ptr, fsx.cwd, lt.ptr }) catch return error.Unexpected;
    const input = try std.fmt.allocPrint(gpa, "{s}/a/b", .{link});
    defer gpa.free(input);
    const got = switch (try physical(gpa, input)) {
        .err => |e| {
            gpa.free(e);
            return error.Unexpected;
        },
        .ok => |p| p,
    };
    defer gpa.free(got);
    const canon = try eb.realpathAlloc(gpa, real);
    defer gpa.free(canon);
    const expect = try std.fmt.allocPrint(gpa, "{s}/a/b", .{canon});
    defer gpa.free(expect);
    try std.testing.expectEqualStrings(expect, got);
}

test "cache operation keeps letters digits underscore and dash" {
    const gpa = std.testing.allocator;
    const id = try cacheOperation(gpa, "run/1", "cpu arch");
    defer gpa.free(id);
    try std.testing.expectEqualStrings("run_1-cpu_arch", id);
}

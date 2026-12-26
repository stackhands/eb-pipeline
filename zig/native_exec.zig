//! Native Zig execution primitives replacing embedded shell wrappers
//! (`MODULE_SCRIPT`, `JOB_DIR_SCRIPT`, `JOB_DIR_RESUME_SCRIPT`,
//! `REBUILD_DISPATCH`) and `env -0` subprocesses with direct `zig_common`
//! library calls (`lmod`, `fsx`, `sys`, `proc`, `env`).
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const module_setup = @import("module_setup.zig");

const Allocator = std.mem.Allocator;

/// Resolve the physical path of `path`: its longest existing directory prefix
/// canonicalized via `zig_common.fsx.realpath`, with any non-existent suffix
/// appended as written.
///
/// Replaces the shell `phys()` function (`dirname`/`basename`/`cd -P`/`pwd -P`)
/// with zero subshells.
pub fn physPath(gpa: Allocator, path: []const u8) ![]u8 {
    var rest_parts: std.ArrayList([]const u8) = .empty;
    defer rest_parts.deinit(gpa);

    var cur: []const u8 = path;
    while (true) {
        if (zc.fsx.statAt(zc.fsx.cwd, cur, true)) |st| {
            if (st.isDir()) break;
        } else |_| {}

        const base = std.fs.path.basename(cur);
        const dir = std.fs.path.dirname(cur) orelse ".";
        if (base.len == 0 or std.mem.eql(u8, dir, cur)) break;
        try rest_parts.append(gpa, base);
        cur = dir;
    }

    var rbuf: [zc.sys.path_max]u8 = undefined;
    const real_prefix = try zc.fsx.realpath(zc.fsx.cwd, cur, &rbuf);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const trimmed_prefix = std.mem.trimEnd(u8, real_prefix, "/");
    try out.appendSlice(gpa, trimmed_prefix);
    var i: usize = rest_parts.items.len;
    while (i > 0) {
        i -= 1;
        try out.append(gpa, '/');
        try out.appendSlice(gpa, rest_parts.items[i]);
    }
    if (out.items.len == 0) {
        try out.append(gpa, '/');
    }
    const prefix_for_check = if (trimmed_prefix.len == 0) "/" else trimmed_prefix;
    const normalized = try normalizeUnderPrefix(gpa, prefix_for_check, out.items);
    out.deinit(gpa);
    return normalized;
}

fn isUnderPrefix(prefix: []const u8, path: []const u8) bool {
    if (prefix.len == 0 or std.mem.eql(u8, prefix, "/")) {
        return path.len > 0 and path[0] == '/';
    }
    if (std.mem.eql(u8, prefix, path)) return true;
    return path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/';
}

fn normalizeLexical(gpa: Allocator, joined: []const u8) ![]u8 {
    if (joined.len == 0 or joined[0] != '/') return error.NotDir;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (parts.items.len == 0) continue;
            _ = parts.pop();
            continue;
        }
        try parts.append(gpa, comp);
    }
    var norm: std.ArrayList(u8) = .empty;
    errdefer norm.deinit(gpa);
    if (parts.items.len == 0) {
        try norm.append(gpa, '/');
    } else {
        for (parts.items) |comp| {
            try norm.append(gpa, '/');
            try norm.appendSlice(gpa, comp);
        }
    }
    return norm.toOwnedSlice(gpa);
}

fn normalizeUnderPrefix(gpa: Allocator, prefix: []const u8, joined: []const u8) ![]u8 {
    const norm = try normalizeLexical(gpa, joined);
    errdefer gpa.free(norm);
    const prefix_in = if (prefix.len == 0) "/" else prefix;
    const norm_prefix = try normalizeLexical(gpa, prefix_in);
    defer gpa.free(norm_prefix);
    if (!isUnderPrefix(norm_prefix, norm)) return error.NotDir;
    return norm;
}

fn safeJobToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '.', '@', '%' => {},
        else => return false,
    };
    return true;
}

fn literalTemplateRoot(template: []const u8) ?[]const u8 {
    if (template.len == 0 or template[0] != '/') return null;
    const cut_job = std.mem.indexOf(u8, template, "{job}");
    const cut_user = std.mem.indexOf(u8, template, "{user}");
    const cut: usize = if (cut_job == null and cut_user == null)
        template.len
    else if (cut_job == null)
        cut_user.?
    else if (cut_user == null)
        cut_job.?
    else
        @min(cut_job.?, cut_user.?);
    if (cut == 0) return null;
    const end = if (cut == template.len or template[cut - 1] == '/')
        cut
    else
        (std.mem.lastIndexOfScalar(u8, template[0..cut], '/') orelse return null);
    const trimmed = std.mem.trimEnd(u8, template[0..end], "/");
    if (trimmed.len == 0) return "/";
    if (trimmed[0] != '/') return null;
    return trimmed;
}

/// Replace all occurrences of `needle` in `haystack` with `replacement`.
pub fn replaceAll(gpa: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) Allocator.Error![]u8 {
    if (needle.len == 0) return gpa.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        try out.appendSlice(gpa, haystack[pos..idx]);
        try out.appendSlice(gpa, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(gpa, haystack[pos..]);
    return out.toOwnedSlice(gpa);
}

/// Direct `execve(2)` with PATH resolution via `zig_common.proc.resolveExecutable`.
/// Returns an exit code (127 not found, 126 permission/exec error) only if `execve` fails.
pub fn execDirect(gpa: Allocator, argv: []const []const u8, env_builder_opt: ?*zc.env.Builder, fallback_env: zc.env.Env, fallback_envp: zc.proc.Envp) u8 {
    if (argv.len == 0) {
        eb.logLine("eb-pipeline: empty command");
        return 127;
    }

    const path_env: ?[]const u8 = if (env_builder_opt) |b| b.get("PATH") else fallback_env.get("PATH");
    const envp: zc.proc.Envp = if (env_builder_opt) |b|
        b.envp() catch {
            eb.logLine("eb-pipeline: out of memory building environment");
            return 1;
        }
    else
        fallback_envp;

    const self_fallback: ?[]u8 = if (std.mem.eql(u8, argv[0], "eb-pipeline"))
        eb.selfExePath(gpa) catch null
    else
        null;
    const resolved = self_fallback orelse (zc.proc.resolveExecutable(gpa, argv[0], path_env) catch {
        eb.logLine("eb-pipeline: out of memory resolving executable");
        return 1;
    } orelse {
        eb.logPrint("eb-pipeline: cannot execute `{s}`: No such file or directory", .{argv[0]});
        return 127;
    });
    defer gpa.free(resolved);

    const exe_z = allocZ(gpa, resolved) catch return 1;
    defer gpa.free(exe_z);

    const c_argv = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return 1;
    var filled: usize = 0;
    defer {
        for (c_argv[0..filled]) |p| {
            if (p) |ptr| gpa.free(std.mem.span(ptr));
        }
        gpa.free(c_argv);
    }
    for (argv, 0..) |arg, idx| {
        const z = allocZ(gpa, arg) catch return 1;
        c_argv[idx] = z.ptr;
        filled = idx + 1;
    }

    const rc = linux.execve(exe_z.ptr, c_argv.ptr, envp);
    const e = linux.errno(rc);
    const msg = eb.formatErrno(gpa, e) catch "execve failed";
    defer if (!std.mem.eql(u8, msg, "execve failed")) gpa.free(msg);
    eb.logPrint("eb-pipeline: cannot execute `{s}`: {s}", .{ argv[0], msg });
    return if (e == .NOENT) 127 else 126;
}

/// Native Zig replacement for `sh -c REBUILD_DISPATCH`:
/// `eb-pipeline __rebuild-dispatch <MODULE> <MODE_FILE> <N> <STAGED[0..N]> <PLAIN...>`
///
/// Checks on the executing build node whether `<MODULE>.lua` or `<MODULE>` is a
/// regular file (`fsx.statAt`), writes `"staged\n"` or `"plain\n"` to `<MODE_FILE>`,
/// canonicalizes `--software`, `--modules`, and `--state-root` arguments before `--`
/// using `physPath` when staged, and directly `execve`s the selected command.
pub fn runRebuildDispatch(gpa: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) u8 {
    if (args.len < 3) {
        eb.logLine("eb-pipeline: __rebuild-dispatch requires MODULE MODE N [STAGED...] [PLAIN...]");
        return 70;
    }
    const module_base = args[0];
    const mode_path = args[1];
    const staged_count = std.fmt.parseInt(usize, args[2], 10) catch {
        eb.logPrint("eb-pipeline: __rebuild-dispatch invalid count `{s}`", .{args[2]});
        return 70;
    };
    const rest = args[3..];
    if (staged_count > rest.len) {
        eb.logLine("eb-pipeline: __rebuild-dispatch count exceeds command arguments");
        return 70;
    }

    const lua_path = std.fmt.allocPrint(gpa, "{s}.lua", .{module_base}) catch return 70;
    defer gpa.free(lua_path);

    const is_installed = isRegularFile(lua_path) or isRegularFile(module_base);

    const mode_text: []const u8 = if (is_installed) "staged\n" else "plain\n";
    writeModeFile(mode_path, mode_text) catch {
        return 70;
    };

    if (is_installed) {
        const staged_raw = rest[0..staged_count];
        var staged_out: std.ArrayList([]const u8) = .empty;
        defer staged_out.deinit(gpa);
        var owned_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_paths.items) |p| gpa.free(p);
            owned_paths.deinit(gpa);
        }

        var prev: []const u8 = "";
        var ended = false;
        for (staged_raw) |arg| {
            var out_arg = arg;
            if (!ended) {
                if (std.mem.eql(u8, prev, "--software") or
                    std.mem.eql(u8, prev, "--modules") or
                    std.mem.eql(u8, prev, "--state-root"))
                {
                    const resolved = physPath(gpa, arg) catch return 70;
                    owned_paths.append(gpa, resolved) catch {
                        gpa.free(resolved);
                        return 70;
                    };
                    out_arg = resolved;
                } else if (std.mem.startsWith(u8, arg, "--software=") or
                    std.mem.startsWith(u8, arg, "--modules=") or
                    std.mem.startsWith(u8, arg, "--state-root="))
                {
                    const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return 70;
                    const resolved = physPath(gpa, arg[eq + 1 ..]) catch return 70;
                    const joined = std.fmt.allocPrint(gpa, "{s}{s}", .{ arg[0 .. eq + 1], resolved }) catch {
                        gpa.free(resolved);
                        return 70;
                    };
                    gpa.free(resolved);
                    owned_paths.append(gpa, joined) catch {
                        gpa.free(joined);
                        return 70;
                    };
                    out_arg = joined;
                }
                if (std.mem.eql(u8, arg, "--")) {
                    ended = true;
                }
            }
            staged_out.append(gpa, out_arg) catch return 70;
            prev = arg;
        }
        return execDirect(gpa, staged_out.items, null, env_map, envp);
    } else {
        const plain_argv = rest[staged_count..];
        return execDirect(gpa, plain_argv, null, env_map, envp);
    }
}

fn isRegularFile(path: []const u8) bool {
    const st = zc.fsx.statAt(zc.fsx.cwd, path, true) catch return false;
    return st.isReg();
}

fn writeModeFile(path: []const u8, text: []const u8) !void {
    const fd = try zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o644);
    defer zc.sys.close(fd);
    try zc.sys.writeAll(fd, text);
    try zc.sys.fchmod(fd, 0o644);
}

/// Resolve the current user name without spawning `id -un`:
/// checks `SLURM_JOB_USER`, then scans `/etc/passwd` for `geteuid()`,
/// then falls back to `USER`, then numeric uid.
pub fn resolveJobUser(gpa: Allocator, env_map: zc.env.Env) Allocator.Error![]u8 {
    if (env_map.get("SLURM_JOB_USER")) |u| {
        if (u.len > 0) return gpa.dupe(u8, u);
    }
    const euid = linux.geteuid();
    if (lookupPasswdUser(gpa, euid)) |name| {
        return name;
    }
    if (env_map.get("USER")) |u| {
        if (u.len > 0) return gpa.dupe(u8, u);
    }
    return std.fmt.allocPrint(gpa, "{d}", .{euid});
}

fn lookupPasswdUser(gpa: Allocator, uid: linux.uid_t) ?[]u8 {
    const fd = zc.sys.openat(zc.fsx.cwd, "/etc/passwd", .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer zc.sys.close(fd);
    const bytes = zc.fsx.readAll(gpa, fd, 4 * 1024 * 1024) catch return null;
    defer gpa.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue; // passwd
        const uid_str = fields.next() orelse continue;
        const parsed = std.fmt.parseInt(linux.uid_t, uid_str, 10) catch continue;
        if (parsed == uid and name.len > 0) {
            return gpa.dupe(u8, name) catch null;
        }
    }
    return null;
}

fn isWritableDir(path: []const u8) bool {
    var zbuf: [zc.sys.path_max:0]u8 = undefined;
    const zp = zc.sys.z(&zbuf, path) catch return false;
    const rc = linux.faccessat(zc.fsx.cwd, zp.ptr, linux.W_OK, 0);
    return linux.errno(rc) == .SUCCESS;
}

pub fn mkdirAllNative(gpa: Allocator, path: []const u8) zc.sys.Error!void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    if (zc.fsx.statAt(zc.fsx.cwd, path, true)) |st| {
        if (st.isDir()) return;
        return error.NotDir;
    } else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }

    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0 and !std.mem.eql(u8, parent, path)) {
            try mkdirAllNative(gpa, parent);
        }
    }

    var zbuf: [zc.sys.path_max:0]u8 = undefined;
    const zp = try zc.sys.z(&zbuf, path);
    _ = zc.sys.call(linux.mkdirat, .{ zc.fsx.cwd, zp.ptr, @as(linux.mode_t, 0o755) }) catch |err| switch (err) {
        error.Exists => blk: {
            const st = try zc.fsx.statAt(zc.fsx.cwd, path, true);
            if (!st.isDir()) return error.NotDir;
            break :blk 0;
        },
        else => return err,
    };
}

fn allocZ(gpa: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    const buf = try gpa.allocSentinel(u8, s.len, 0);
    @memcpy(buf, s);
    return buf;
}

/// Native Zig replacement for `bash -c JOB_DIR_SCRIPT` and `JOB_DIR_RESUME_SCRIPT`:
/// `eb-pipeline __job-dir [--resume] -- <CMD...>`
///
/// Expands `{job}` and `{user}` in `EB_PIPELINE_JOB_DIR`, validates ownership,
/// non-symlink, and writability via `zig_common.fsx.statAt` + `faccessat`,
/// optionally creates the requeued workspace `<d>/<repo>.r<count>` under
/// `--resume`, rewrites `EASYBUILD_BUILDPATH` and `EASYBUILD_TMPDIR`, and
/// directly `execve`s `<CMD...>`.
pub fn runJobDir(gpa: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) u8 {
    var resume_mode = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--resume")) {
            resume_mode = true;
        } else if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        } else {
            break;
        }
    }
    const cmd = args[i..];

    const job_id = env_map.get("SLURM_JOB_ID") orelse "";
    if (job_id.len == 0) {
        eb.logLine("eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory");
        return 1;
    }

    const template = env_map.get("EB_PIPELINE_JOB_DIR") orelse "";
    const user = resolveJobUser(gpa, env_map) catch return 1;
    defer gpa.free(user);
    if (!safeJobToken(job_id) or !safeJobToken(user)) {
        eb.logPrint("eb-pipeline: job {s} has a job id or user that cannot name a directory", .{job_id});
        return 1;
    }
    const template_root = literalTemplateRoot(template) orelse {
        eb.logPrint("eb-pipeline: job {s} has a filesystems.job_dir template that is not an absolute path", .{job_id});
        return 1;
    };

    const d_step1 = replaceAll(gpa, template, "{job}", job_id) catch return 1;
    defer gpa.free(d_step1);
    const expanded = replaceAll(gpa, d_step1, "{user}", user) catch return 1;
    const norm = normalizeUnderPrefix(gpa, template_root, expanded) catch {
        gpa.free(expanded);
        eb.logPrint("eb-pipeline: job {s} would leave the directory filesystems.job_dir names", .{job_id});
        return 1;
    };
    gpa.free(expanded);
    var dir = norm;
    defer gpa.free(dir);

    const euid = linux.geteuid();
    if (!verifyJobDir(dir, job_id, euid, true)) {
        return 1;
    }

    if (resume_mode) {
        const restart_count = env_map.get("SLURM_RESTART_COUNT") orelse "";
        const repo = env_map.get("EB_PIPELINE_WORKSPACE_REPO") orelse "";
        if (restart_count.len > 0 and !std.mem.eql(u8, restart_count, "0") and repo.len > 0) {
            if (!safeJobToken(restart_count) or !safeJobToken(repo)) {
                eb.logPrint("eb-pipeline: job {s} has a restart count or workspace name that cannot name a directory", .{job_id});
                return 1;
            }
            const sub = std.fmt.allocPrint(gpa, "{s}/{s}.r{s}", .{ dir, repo, restart_count }) catch return 1;
            const sub_norm = normalizeUnderPrefix(gpa, dir, sub) catch {
                gpa.free(sub);
                eb.logPrint("eb-pipeline: job {s} would leave the directory filesystems.job_dir names", .{job_id});
                return 1;
            };
            gpa.free(sub);
            const leaf = std.fmt.allocPrint(gpa, "{s}.r{s}", .{ repo, restart_count }) catch {
                gpa.free(sub_norm);
                return 1;
            };
            defer gpa.free(leaf);
            const parent_fd = zc.sys.openat(zc.fsx.cwd, dir, .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
            }, 0) catch {
                eb.logPrint("eb-pipeline: job {s} cannot create {s}, which filesystems.job_dir names for a requeued job", .{ job_id, sub_norm });
                gpa.free(sub_norm);
                return 1;
            };
            defer zc.sys.close(parent_fd);
            var zbuf: [zc.sys.path_max:0]u8 = undefined;
            const zp = zc.sys.z(&zbuf, leaf) catch {
                gpa.free(sub_norm);
                return 1;
            };
            _ = zc.sys.call(linux.mkdirat, .{ parent_fd, zp.ptr, @as(linux.mode_t, 0o700) }) catch |err| switch (err) {
                error.Exists => {},
                else => {
                    eb.logPrint("eb-pipeline: job {s} cannot create {s}, which filesystems.job_dir names for a requeued job", .{ job_id, sub_norm });
                    gpa.free(sub_norm);
                    return 1;
                },
            };
            gpa.free(dir);
            dir = sub_norm;
            if (!verifyJobDir(dir, job_id, euid, false)) {
                return 1;
            }
        }
    }

    var builder = zc.env.Builder.fromEnv(gpa, env_map) catch return 1;
    defer builder.deinit();
    builder.set("EB_PIPELINE_JOB_DIR", dir) catch return 1;

    const bp_raw = env_map.get("EASYBUILD_BUILDPATH") orelse "";
    const bp = replaceAll(gpa, bp_raw, "{job_dir}", dir) catch return 1;
    defer gpa.free(bp);
    builder.set("EASYBUILD_BUILDPATH", bp) catch return 1;

    const tmp_raw = env_map.get("EASYBUILD_TMPDIR") orelse "";
    const tmp = replaceAll(gpa, tmp_raw, "{job_dir}", dir) catch return 1;
    defer gpa.free(tmp);
    builder.set("EASYBUILD_TMPDIR", tmp) catch return 1;

    return execDirect(gpa, cmd, &builder, env_map, envp);
}

fn verifyJobDir(dir: []const u8, job_id: []const u8, euid: linux.uid_t, with_detail: bool) bool {
    const lstat = zc.fsx.statAt(zc.fsx.cwd, dir, false) catch {
        eb.logPrint("eb-pipeline: job {s} has no directory {s} that it can write to, which filesystems.job_dir names", .{ job_id, dir });
        return false;
    };
    if (lstat.isLink()) {
        const suffix: []const u8 = if (with_detail) ": it is a symbolic link" else "";
        eb.logPrint("eb-pipeline: job {s} has no directory {s} that it can write to, which filesystems.job_dir names{s}", .{ job_id, dir, suffix });
        return false;
    }
    if (!lstat.isDir()) {
        eb.logPrint("eb-pipeline: job {s} has no directory {s} that it can write to, which filesystems.job_dir names", .{ job_id, dir });
        return false;
    }
    if (lstat.uid != euid) {
        const suffix: []const u8 = if (with_detail) ": another user owns it" else "";
        eb.logPrint("eb-pipeline: job {s} has no directory {s} that it can write to, which filesystems.job_dir names{s}", .{ job_id, dir, suffix });
        return false;
    }
    if (!isWritableDir(dir)) {
        eb.logPrint("eb-pipeline: job {s} has no directory {s} that it can write to, which filesystems.job_dir names", .{ job_id, dir });
        return false;
    }
    return true;
}

/// Purge, use and load through Lmod, in process.
/// Null on success, or the Lmod exit code.
pub fn applyLmodNative(
    gpa: Allocator,
    lmod_cmd: []const u8,
    builder: *zc.env.Builder,
    stderr_out: ?*std.ArrayList(u8),
) !?u8 {
    if (builder.get("EB_PIPELINE_UNUSE_PATH")) |u| {
        if (u.len > 0) {
            try builder.set("MODULEPATH", "");
        }
    }

    {
        const res = zc.lmod.applyOp(gpa, lmod_cmd, builder, "purge", &.{}, .{}) catch {
            return 1;
        };
        defer res.deinit(gpa);
        if (stderr_out) |buf| {
            try buf.appendSlice(gpa, res.stderr);
        } else if (res.stderr.len > 0) {
            zc.cli.put(2, res.stderr);
        }
        if (res.failed) {
            const code = res.term.code();
            return if (code != 0) @intCast(@min(code, 255)) else 1;
        }
    }

    if (builder.get("EESSI_SITE_BOOTSTRAP_MODULEPATH")) |boot| {
        if (boot.len > 0) {
            const boot_copy = try gpa.dupe(u8, boot);
            defer gpa.free(boot_copy);
            const res = zc.lmod.applyOp(gpa, lmod_cmd, builder, "use", &.{boot_copy}, .{}) catch {
                return 1;
            };
            defer res.deinit(gpa);
            if (stderr_out) |buf| {
                try buf.appendSlice(gpa, res.stderr);
            } else if (res.stderr.len > 0) {
                zc.cli.put(2, res.stderr);
            }
            if (res.failed) {
                const code = res.term.code();
                return if (code != 0) @intCast(@min(code, 255)) else 1;
            }
        }
    }

    if (builder.get("EB_PIPELINE_MODULES")) |mods| {
        const mods_copy = try gpa.dupe(u8, mods);
        defer gpa.free(mods_copy);
        var it = std.mem.tokenizeAny(u8, mods_copy, " \t\r\n");
        while (it.next()) |mod_name| {
            const res = zc.lmod.applyOp(gpa, lmod_cmd, builder, "load", &.{mod_name}, .{}) catch {
                return 1;
            };
            defer res.deinit(gpa);
            if (stderr_out) |buf| {
                try buf.appendSlice(gpa, res.stderr);
            } else if (res.stderr.len > 0) {
                zc.cli.put(2, res.stderr);
            }
            if (res.failed) {
                const code = res.term.code();
                return if (code != 0) @intCast(@min(code, 255)) else 1;
            }
        }
    }

    return null;
}

/// Native replacement for `bash -c MODULE_SCRIPT`.
/// `eb-pipeline __module-exec [--shell SHELL] -- <CMD...>`.
///
/// `module_setup.locate` reads the setup as data and names the module command.
/// `execve` starts the user's command, and `--shell` starts no shell.
pub fn runModuleExec(gpa: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--shell") and i + 1 < args.len) {
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        } else {
            break;
        }
    }
    const cmd = args[i..];
    if (cmd.len == 0) {
        eb.logLine("eb-pipeline: __module-exec requires a command after `--`");
        return 2;
    }

    var builder = zc.env.Builder.fromEnv(gpa, env_map) catch return 1;
    defer builder.deinit();
    const setup = (module_setup.locate(gpa, &builder) catch return 1) orelse {
        const setup_file = env_map.get("EB_PIPELINE_SHELL_INIT") orelse "";
        if (setup_file.len > 0) {
            eb.logPrint("eb-pipeline: no module command in {s}: Lmod or Environment Modules must be named there", .{setup_file});
        } else {
            eb.logLine("eb-pipeline: no module command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job");
        }
        return 1;
    };
    defer gpa.free(setup.cmd);
    switch (setup.kind) {
        .lmod => {
            if (applyLmodNative(gpa, setup.cmd, &builder, null) catch return 1) |fail_code| {
                return fail_code;
            }
        },
        .modules => {
            if (applyModulesNative(gpa, setup.cmd, &builder) catch return 1) |fail_code| {
                return fail_code;
            }
        },
    }
    return execDirect(gpa, cmd, &builder, env_map, envp);
}

/// Purge, use and load through Environment Modules.
/// `modulecmd python` prints the assignments, and no shell is started.
/// Null on success, or the modulecmd exit code.
pub fn applyModulesNative(gpa: Allocator, modules_cmd: []const u8, builder: *zc.env.Builder) !?u8 {
    if (builder.get("EB_PIPELINE_UNUSE_PATH")) |u| {
        if (u.len > 0) try builder.set("MODULEPATH", "");
    }
    if (try module_setup.applyModules(gpa, builder, modules_cmd, "purge", &.{})) |code| return code;
    if (builder.get("EESSI_SITE_BOOTSTRAP_MODULEPATH")) |boot| {
        if (boot.len > 0) {
            const boot_copy = try gpa.dupe(u8, boot);
            defer gpa.free(boot_copy);
            if (try module_setup.applyModules(gpa, builder, modules_cmd, "use", &.{boot_copy})) |code| return code;
        }
    }
    if (builder.get("EB_PIPELINE_MODULES")) |mods| {
        const mods_copy = try gpa.dupe(u8, mods);
        defer gpa.free(mods_copy);
        var it = std.mem.tokenizeAny(u8, mods_copy, " \t\r\n");
        while (it.next()) |mod_name| {
            if (try module_setup.applyModules(gpa, builder, modules_cmd, "load", &.{mod_name})) |code| return code;
        }
    }
    return null;
}

/// Native `eb-pipeline __env0`: write the process environment as NUL-delimited
/// `KEY=VALUE\0` entries directly to stdout, without invoking external `env -0`.
pub fn runEnv0(gpa: Allocator, env_map: zc.env.Env) u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (env_map.entries) |entry_z| {
        const entry = std.mem.span(entry_z);
        out.appendSlice(gpa, entry) catch return 1;
        out.append(gpa, 0) catch return 1;
    }
    if (eb.writeStdoutChecked(gpa, out.items) catch return 1) |msg| {
        defer gpa.free(msg);
        eb.logLine(msg);
        return 1;
    }
    return 0;
}

/// Native `eb-pipeline __inventory-emit` calling `zig_common.inventory`
/// directly instead of shelling out to `eb-where emit`.
///
/// Accepts: `--target TARGET --shard SHARD --modules-dir DIR... --out-dir DIR
///           [--scope arch|noarch] [--key FILE]`
pub fn runInventoryEmit(gpa: Allocator, args: []const []const u8) u8 {
    var target: ?[]const u8 = null;
    var shard: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var scope_opt: ?zc.inventory.Scope = null;
    var key_path: ?[]const u8 = null;
    var modules_dirs: std.ArrayList([]const u8) = .empty;
    defer modules_dirs.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--target") and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (std.mem.eql(u8, a, "--shard") and i + 1 < args.len) {
            i += 1;
            shard = args[i];
        } else if (std.mem.eql(u8, a, "--modules-dir") and i + 1 < args.len) {
            i += 1;
            modules_dirs.append(gpa, args[i]) catch return 1;
        } else if (std.mem.eql(u8, a, "--out-dir") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, a, "--scope") and i + 1 < args.len) {
            i += 1;
            scope_opt = zc.inventory.Scope.parse(args[i]) orelse {
                eb.logPrint("eb-pipeline: __inventory-emit invalid --scope `{s}`", .{args[i]});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--key") and i + 1 < args.len) {
            i += 1;
            key_path = args[i];
        } else {
            eb.logPrint("eb-pipeline: __inventory-emit unexpected argument `{s}`", .{a});
            return 2;
        }
    }

    if (target == null or shard == null or out_dir == null or modules_dirs.items.len == 0) {
        eb.logLine("eb-pipeline: __inventory-emit requires --target, --shard, --out-dir, and --modules-dir");
        return 2;
    }

    const eff_scope: zc.inventory.Scope = scope_opt orelse
        (if (std.mem.eql(u8, target.?, "noarch")) .noarch else .arch);

    var ts_buf: [20]u8 = undefined;
    const now_sec: i64 = @divTrunc(eb.realtimeMs(), 1000);
    const ts = zc.time.formatRfc3339Utc(&ts_buf, now_sec);

    var inv = zc.inventory.scanModulesDirs(gpa, modules_dirs.items, .{
        .target = target.?,
        .shard = shard.?,
        .scope = eff_scope,
        .tree = modules_dirs.items[0],
        .generated_at = ts,
        .producer = "eb-pipeline/zig_common.inventory",
    }) catch |err| {
        eb.logPrint("eb-pipeline: inventory scan failed: {s}", .{@errorName(err)});
        return 1;
    };
    defer inv.deinit(gpa);

    if (key_path) |kp| {
        const key_pair = zc.inventory.readSigningKeyFile(gpa, kp, out_dir.?) catch |err| {
            eb.logPrint("eb-pipeline: cannot load inventory signing key {s}: {s}", .{ kp, @errorName(err) });
            return 1;
        };
        zc.inventory.signInventory(gpa, &inv, key_pair) catch |err| {
            eb.logPrint("eb-pipeline: cannot sign inventory: {s}", .{@errorName(err)});
            return 1;
        };
    }

    const written = zc.inventory.writeShardInventory(gpa, out_dir.?, &inv) catch |err| {
        eb.logPrint("eb-pipeline: cannot write shard inventory to {s}: {s}", .{ out_dir.?, @errorName(err) });
        return 1;
    };
    defer gpa.free(written);
    return 0;
}

/// The first line of `log` in which `runJobDir` reports a job-dir refusal, trimmed.
pub fn jobDirRefusal(log_text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, log_text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.indexOf(u8, trimmed, "eb-pipeline: ") != null and
            std.mem.indexOf(u8, trimmed, "filesystems.job_dir names") != null)
        {
            return trimmed;
        }
    }
    return null;
}

fn writeMode(path: []const u8, body: []const u8, mode: linux.mode_t) !void {
    const fd = try zc.sys.openat(zc.fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
    defer zc.sys.close(fd);
    try zc.sys.writeAll(fd, body);
    try zc.sys.fchmod(fd, mode);
}

fn freshTemp(gpa: Allocator, prefix: []const u8) ![]u8 {
    const empty_env = zc.env.Env{ .entries = &.{} };
    return switch (try eb.privateTempDir(gpa, empty_env, prefix)) {
        .ok => |p| p,
        .err => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    };
}

test {
    _ = module_setup;
}

test "runModuleExec refuses a missing setup file and starts no shell" {
    const gpa = std.testing.allocator;
    var builder = zc.env.Builder.init(gpa);
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", "/no/such/eb-pipeline-module-setup");
    try builder.set("PATH", "/no/such/bin");
    const envp = try builder.envp();
    const env_map = zc.env.Env.fromEnvp(envp);
    const code = runModuleExec(gpa, &.{ "--shell", "bash", "--", "true" }, env_map, envp);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "locate reads Lmod beside the setup file" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-lmod");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const init_dir = try std.fs.path.join(gpa, &.{ tmp, "pkg", "init" });
    defer gpa.free(init_dir);
    try mkdirAllNative(gpa, init_dir);
    const libexec = try std.fs.path.join(gpa, &.{ tmp, "pkg", "libexec" });
    defer gpa.free(libexec);
    try mkdirAllNative(gpa, libexec);
    const lmod = try std.fs.path.join(gpa, &.{ libexec, "lmod" });
    defer gpa.free(lmod);
    try writeMode(lmod, "not a shell\n", 0o755);
    const init = try std.fs.path.join(gpa, &.{ init_dir, "bash" });
    defer gpa.free(init);
    try writeMode(init, "export LMOD_CMD=$LMOD_PKG/libexec/lmod\n", 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.lmod, setup.kind);
    try std.testing.expectEqualStrings(lmod, setup.cmd);
}

test "locate applies Environment Modules through modulecmd" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-cmd");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const cmd = try std.fs.path.join(gpa, &.{ tmp, "modulecmd.tcl" });
    defer gpa.free(cmd);
    var src: [zc.sys.path_max:0]u8 = undefined;
    var dst: [zc.sys.path_max:0]u8 = undefined;
    _ = try zc.sys.call(linux.symlinkat, .{
        (try zc.sys.z(&src, "/bin/true")).ptr,
        zc.fsx.cwd,
        (try zc.sys.z(&dst, cmd)).ptr,
    });
    const init = try std.fs.path.join(gpa, &.{ tmp, "init.sh" });
    defer gpa.free(init);
    const text = try std.fmt.allocPrint(gpa, "_mlcode=$(tclsh '{s}' sh autoinit)\n", .{cmd});
    defer gpa.free(text);
    try writeMode(init, text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.modules, setup.kind);
    try std.testing.expectEqualStrings(cmd, setup.cmd);
}

test "locate returns null for a comment-only setup file beside ambient module commands" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-ambient");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const ambient_lmod = try std.fs.path.join(gpa, &.{ tmp, "ambient-lmod" });
    defer gpa.free(ambient_lmod);
    try writeMode(ambient_lmod, "not a shell\n", 0o755);
    const ambient_modules = try std.fs.path.join(gpa, &.{ tmp, "ambient-modulecmd" });
    defer gpa.free(ambient_modules);
    try writeMode(ambient_modules, "not a shell\n", 0o755);
    const init = try std.fs.path.join(gpa, &.{ tmp, "setup" });
    defer gpa.free(init);
    try writeMode(init, "# names no module command\n\n# still none\n", 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    try builder.set("LMOD_CMD", ambient_lmod);
    try builder.set("MODULES_CMD", ambient_modules);
    const setup = try module_setup.locate(gpa, &builder);
    if (setup) |found| gpa.free(found.cmd);
    try std.testing.expect(setup == null);
}

test "locate takes LMOD_CMD from a sourced setup file over the ambient LMOD_CMD" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-sourced");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const ambient_lmod = try std.fs.path.join(gpa, &.{ tmp, "ambient-lmod" });
    defer gpa.free(ambient_lmod);
    try writeMode(ambient_lmod, "not a shell\n", 0o755);
    const real_lmod = try std.fs.path.join(gpa, &.{ tmp, "real-lmod" });
    defer gpa.free(real_lmod);
    try writeMode(real_lmod, "not a shell\n", 0o755);
    const inner = try std.fs.path.join(gpa, &.{ tmp, "inner" });
    defer gpa.free(inner);
    const inner_text = try std.fmt.allocPrint(gpa, "export LMOD_CMD={s}\n", .{real_lmod});
    defer gpa.free(inner_text);
    try writeMode(inner, inner_text, 0o644);
    const outer = try std.fs.path.join(gpa, &.{ tmp, "outer" });
    defer gpa.free(outer);
    const outer_text = try std.fmt.allocPrint(gpa, "source {s}\n", .{inner});
    defer gpa.free(outer_text);
    try writeMode(outer, outer_text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", outer);
    try builder.set("LMOD_CMD", ambient_lmod);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.lmod, setup.kind);
    try std.testing.expectEqualStrings(real_lmod, setup.cmd);
}

fn linkTrue(path: []const u8) !void {
    var src: [zc.sys.path_max:0]u8 = undefined;
    var dst: [zc.sys.path_max:0]u8 = undefined;
    _ = try zc.sys.call(linux.symlinkat, .{
        (try zc.sys.z(&src, "/bin/true")).ptr,
        zc.fsx.cwd,
        (try zc.sys.z(&dst, path)).ptr,
    });
}

fn unameMachine(buf: *[64]u8) []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const name = std.mem.sliceTo(&u.machine, 0);
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

test "locate takes EESSI's Lmod from EESSI_CVMFS_REPO, not from the init file's directory" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-eessi");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    var mbuf: [64]u8 = undefined;
    const arch = unameMachine(&mbuf);
    const init = try std.fmt.allocPrint(gpa, "{s}/mirror/versions/2025.06/init/lmod/bash", .{tmp});
    defer gpa.free(init);
    const mirror_lmod = try std.fmt.allocPrint(gpa, "{s}/mirror/versions/2025.06/compat/linux/{s}/usr/share/Lmod/libexec/lmod", .{ tmp, arch });
    defer gpa.free(mirror_lmod);
    const other = try std.fmt.allocPrint(gpa, "{s}/other", .{tmp});
    defer gpa.free(other);
    const other_lmod = try std.fmt.allocPrint(gpa, "{s}/versions/2025.06/compat/linux/{s}/usr/share/Lmod/libexec/lmod", .{ other, arch });
    defer gpa.free(other_lmod);
    const modulepath = try std.fmt.allocPrint(gpa, "{s}/init/modules", .{other});
    defer gpa.free(modulepath);

    try mkdirAllNative(gpa, std.fs.path.dirname(init).?);
    try mkdirAllNative(gpa, std.fs.path.dirname(mirror_lmod).?);
    try mkdirAllNative(gpa, std.fs.path.dirname(other_lmod).?);
    try writeMode(init, "# eessi lmod init\n", 0o644);
    try linkTrue(mirror_lmod);
    try linkTrue(other_lmod);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    try builder.set("EESSI_CVMFS_REPO", other);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.lmod, setup.kind);
    try std.testing.expectEqualStrings(other_lmod, setup.cmd);
    try std.testing.expectEqualStrings(modulepath, builder.get("MODULEPATH").?);
}

test "locate ignores a modulecmd named only in a comment" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-comment");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const commented = try std.fs.path.join(gpa, &.{ tmp, "modulecmd.tcl" });
    defer gpa.free(commented);
    try writeMode(commented, "not a shell\n", 0o755);
    const init = try std.fs.path.join(gpa, &.{ tmp, "setup" });
    defer gpa.free(init);
    const text = try std.fmt.allocPrint(gpa, "# {s}\n# names no module command\n", .{commented});
    defer gpa.free(text);
    try writeMode(init, text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    try builder.set("EB_PIPELINE_LMOD_CMD", commented);
    const setup = try module_setup.locate(gpa, &builder);
    if (setup) |found| gpa.free(found.cmd);
    try std.testing.expect(setup == null);
}

test "locate uses a later modulecmd when the earlier path is missing" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-later");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const missing = try std.fs.path.join(gpa, &.{ tmp, "gone", "modulecmd.tcl" });
    defer gpa.free(missing);
    const cmd = try std.fs.path.join(gpa, &.{ tmp, "modulecmd.tcl" });
    defer gpa.free(cmd);
    try linkTrue(cmd);
    const init = try std.fs.path.join(gpa, &.{ tmp, "init.sh" });
    defer gpa.free(init);
    const text = try std.fmt.allocPrint(gpa, "_mlcode=$(tclsh '{s}' sh autoinit)\n_mlcode=$(tclsh '{s}' sh autoinit)\n", .{ missing, cmd });
    defer gpa.free(text);
    try writeMode(init, text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", init);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.modules, setup.kind);
    try std.testing.expectEqualStrings(cmd, setup.cmd);
}

test "locate keeps this file's LMOD_CMD when a sourced file assigns a missing one" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-keep");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const parent_lmod = try std.fs.path.join(gpa, &.{ tmp, "parent-lmod" });
    defer gpa.free(parent_lmod);
    try writeMode(parent_lmod, "not a shell\n", 0o755);
    const missing = try std.fs.path.join(gpa, &.{ tmp, "missing-lmod" });
    defer gpa.free(missing);
    const inner = try std.fs.path.join(gpa, &.{ tmp, "inner" });
    defer gpa.free(inner);
    const inner_text = try std.fmt.allocPrint(gpa, "export LMOD_CMD={s}\n", .{missing});
    defer gpa.free(inner_text);
    try writeMode(inner, inner_text, 0o644);
    const outer = try std.fs.path.join(gpa, &.{ tmp, "outer" });
    defer gpa.free(outer);
    const outer_text = try std.fmt.allocPrint(gpa, "source {s}\nexport LMOD_CMD={s}\n", .{ inner, parent_lmod });
    defer gpa.free(outer_text);
    try writeMode(outer, outer_text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", outer);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.lmod, setup.kind);
    try std.testing.expectEqualStrings(parent_lmod, setup.cmd);
}

test "locate takes a sourced command before LMOD_CMD assigned in the same file" {
    const gpa = std.testing.allocator;
    const tmp = try freshTemp(gpa, "eb-mod-order");
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }
    const parent_lmod = try std.fs.path.join(gpa, &.{ tmp, "parent-lmod" });
    defer gpa.free(parent_lmod);
    try writeMode(parent_lmod, "not a shell\n", 0o755);
    const sourced_lmod = try std.fs.path.join(gpa, &.{ tmp, "sourced-lmod" });
    defer gpa.free(sourced_lmod);
    try writeMode(sourced_lmod, "not a shell\n", 0o755);
    const inner = try std.fs.path.join(gpa, &.{ tmp, "inner" });
    defer gpa.free(inner);
    const inner_text = try std.fmt.allocPrint(gpa, "export LMOD_CMD={s}\n", .{sourced_lmod});
    defer gpa.free(inner_text);
    try writeMode(inner, inner_text, 0o644);
    const outer = try std.fs.path.join(gpa, &.{ tmp, "outer" });
    defer gpa.free(outer);
    const outer_text = try std.fmt.allocPrint(gpa, "export LMOD_CMD={s}\nsource {s}\n", .{ parent_lmod, inner });
    defer gpa.free(outer_text);
    try writeMode(outer, outer_text, 0o644);

    var builder = try zc.env.Builder.fromEnv(gpa, .{ .entries = &.{} });
    defer builder.deinit();
    try builder.set("EB_PIPELINE_SHELL_INIT", outer);
    const setup = (try module_setup.locate(gpa, &builder)) orelse return error.TestUnexpectedResult;
    defer gpa.free(setup.cmd);
    try std.testing.expectEqual(module_setup.Kind.lmod, setup.kind);
    try std.testing.expectEqualStrings(sourced_lmod, setup.cmd);
}

test "replaceAll substitutes every occurrence cleanly" {
    const gpa = std.testing.allocator;
    const s = try replaceAll(gpa, "{job_dir}/a/{job_dir}", "{job_dir}", "/local/u.42");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("/local/u.42/a//local/u.42", s);
}

test "physPath resolves symlinks in longest existing prefix and preserves missing suffix" {
    const gpa = std.testing.allocator;
    const empty_env = zc.env.Env{ .entries = &.{} };
    const tmp = switch (try eb.privateTempDir(gpa, empty_env, "eb-phys-test")) {
        .ok => |p| p,
        .err => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    };
    defer {
        eb.removeTree(gpa, tmp);
        gpa.free(tmp);
    }

    const real = try std.fs.path.join(gpa, &.{ tmp, "arch", "ZEN4", "2026" });
    defer gpa.free(real);
    try mkdirAllNative(gpa, real);

    const link_target = try std.fs.path.join(gpa, &.{ tmp, "arch", "ZEN4" });
    defer gpa.free(link_target);
    const link_path = try std.fs.path.join(gpa, &.{ tmp, "sw" });
    defer gpa.free(link_path);
    var zt: [zc.sys.path_max:0]u8 = undefined;
    var zl: [zc.sys.path_max:0]u8 = undefined;
    _ = try zc.sys.call(linux.symlinkat, .{ (try zc.sys.z(&zt, link_target)).ptr, zc.fsx.cwd, (try zc.sys.z(&zl, link_path)).ptr });

    const logical_existing = try std.fs.path.join(gpa, &.{ link_path, "2026" });
    defer gpa.free(logical_existing);
    const got_existing = try physPath(gpa, logical_existing);
    defer gpa.free(got_existing);
    var rbuf: [zc.sys.path_max]u8 = undefined;
    const expect_existing = try zc.fsx.realpath(zc.fsx.cwd, real, &rbuf);
    try std.testing.expectEqualStrings(expect_existing, got_existing);

    const logical_missing = try std.fs.path.join(gpa, &.{ link_path, "state", "sub" });
    defer gpa.free(logical_missing);
    const got_missing = try physPath(gpa, logical_missing);
    defer gpa.free(got_missing);
    const expect_arch = try zc.fsx.realpath(zc.fsx.cwd, link_target, &rbuf);
    const expect_missing = try std.fmt.allocPrint(gpa, "{s}/state/sub", .{expect_arch});
    defer gpa.free(expect_missing);
    try std.testing.expectEqualStrings(expect_missing, got_missing);
}

test "jobDirRefusal finds refusal line" {
    const sample = "some noise\n  eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory  \nother\n";
    try std.testing.expectEqualStrings(
        "eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory",
        jobDirRefusal(sample).?,
    );
    try std.testing.expect(jobDirRefusal("all good\n") == null);
}

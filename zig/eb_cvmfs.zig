//! `eb-cvmfs`: publish one configured cache synchronization in a CVMFS
//! transaction (parity port of `src/bin/eb-cvmfs.rs` on `zig-common`).
const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const archive_manifest = @import("cvmfs_archive");
const sys = zc.sys;
const env_mod = zc.env;

const Allocator = std.mem.Allocator;

const help_text = @embedFile("eb_cvmfs_help");
const timeout_exit: u8 = 124;
const transaction_open_exit: u8 = 3;
const max_timeout_seconds: u64 = @intCast(std.math.maxInt(i32));
const termination_grace_secs: u64 = 1;
const termination_grace_ns: i128 = @as(i128, termination_grace_secs) * 1_000_000_000;
const server_op_timeout_secs: u64 = 900;
const unkillable_grace_ns: i128 = 5 * 1_000_000_000;

var fatal_sig: i32 = 0;

fn onFatalSig(sig: linux.SIG) callconv(.c) void {
    @atomicStore(i32, &fatal_sig, @intCast(@backingInt(sig)), .monotonic);
}

fn fatalSig() i32 {
    return @atomicLoad(i32, &fatal_sig, .monotonic);
}

fn signalExit(sig: i32) u8 {
    if (sig <= 0) return 1;
    const code: i32 = 128 + sig;
    if (code > 255) return 1;
    return @intCast(code);
}

fn assignSignalHandler(act: *linux.Sigaction, handler: linux.Sigaction.handler_fn) void {
    const HandlerT = @TypeOf(@as(linux.Sigaction, undefined).handler);
    const is_fn_ptr = comptime switch (@typeInfo(HandlerT)) {
        .pointer, .optional => true,
        else => false,
    };
    if (comptime is_fn_ptr) {
        act.handler = handler;
    } else {
        act.handler = .{ .handler = handler };
    }
}

fn setDefaultDisposition(sig: anytype) void {
    var act = std.mem.zeroes(linux.Sigaction);
    _ = linux.sigaction(sig, &act, null);
}

fn installParentSignals() void {
    setDefaultDisposition(linux.SIG.CHLD);
    var act = std.mem.zeroes(linux.Sigaction);
    assignSignalHandler(&act, &onFatalSig);
    _ = linux.sigaction(linux.SIG.HUP, &act, null);
    _ = linux.sigaction(linux.SIG.INT, &act, null);
    _ = linux.sigaction(linux.SIG.TERM, &act, null);
}

fn armDeathsig(parent_pid: usize) void {
    const pr_set_pdeathsig: usize = 1;
    _ = linux.syscall5(.prctl, pr_set_pdeathsig, @backingInt(linux.SIG.KILL), 0, 0, 0);
    if (linux.syscall0(.getppid) != parent_pid) linux.exit_group(127);
}

fn childPrepare(parent_pid: usize, exec_pipe_wr: sys.fd_t, own_group: bool) void {
    armDeathsig(parent_pid);
    setDefaultDisposition(linux.SIG.CHLD);
    setDefaultDisposition(linux.SIG.HUP);
    setDefaultDisposition(linux.SIG.INT);
    setDefaultDisposition(linux.SIG.TERM);
    // A private group is only for a timed command, so the timeout can kill
    // that group. With no timeout the child stays in the caller's group.
    if (!own_group) return;
    const pg_rc = linux.syscall2(.setpgid, 0, 0);
    const pg_e = linux.errno(pg_rc);
    if (pg_e != .SUCCESS) {
        const e_code: i32 = @intCast(@backingInt(pg_e));
        const bytes = std.mem.asBytes(&e_code);
        _ = linux.write(exec_pipe_wr, bytes.ptr, bytes.len);
        linux.exit_group(127);
    }
}

const tiocgpgrp: usize = 0x540F;
const tiocspgrp: usize = 0x5410;

fn ttySetForeground(pgid: linux.pid_t) ?linux.pid_t {
    var old: i32 = 0;
    if (linux.errno(linux.syscall3(.ioctl, 0, tiocgpgrp, @intFromPtr(&old))) != .SUCCESS or old <= 0) return null;
    var next: i32 = pgid;
    if (linux.errno(linux.syscall3(.ioctl, 0, tiocspgrp, @intFromPtr(&next))) != .SUCCESS) return null;
    return old;
}

fn ttyRestore(pgid: linux.pid_t) void {
    var next: i32 = pgid;
    _ = linux.syscall3(.ioctl, 0, tiocspgrp, @intFromPtr(&next));
}

const Args = struct {
    check: bool = false,
    dry_run: bool = false,
    abort_stale: bool = false,
    metrics_file: ?[]const u8 = null,
    archive_manifest: ?[]const u8 = null,
    repository: []const u8 = "",
    tag: ?[]const u8 = null,
    tag_description: ?[]const u8 = null,
    verify_cmd: ?[]const u8 = null,
    sync_timeout_secs: ?u64 = null,
    verify_timeout_secs: ?u64 = null,
    publish_timeout_secs: ?u64 = null,
    check_timeout_secs: ?u64 = null,
    sync: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Args, gpa: Allocator) void {
        self.sync.deinit(gpa);
    }
};

/// The verifier: a program and its arguments, started with no shell.
const VerifyCommand = struct {
    words: [][]u8,

    fn deinit(self: VerifyCommand, gpa: Allocator) void {
        for (self.words) |w| gpa.free(w);
        gpa.free(self.words);
    }
};

const Facts = struct {
    exit_code: u8 = 0,
    published_at_seconds: ?f64 = null,
    transaction_duration_seconds: ?f64 = null,
    aborts: u8 = 0,
    timed_out: ?[]const u8 = null,
};

const MetricsGuard = struct {
    path: []const u8,
    lock_fd: sys.fd_t,

    fn init(gpa: Allocator, path: []const u8) !union(enum) { ok: MetricsGuard, err: []u8 } {
        const parent = if (std.fs.path.dirname(path)) |d| (if (d.len > 0) d else ".") else ".";
        const base = blk: {
            const b = std.fs.path.basename(path);
            break :blk if (b.len > 0) b else "metrics";
        };
        const lock_path = try std.fmt.allocPrint(gpa, "{s}/.{s}.lock", .{ parent, base });
        defer gpa.free(lock_path);

        const fd = sys.openat(fsx_cwd, lock_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
        }, 0o600) catch |err| {
            return .{ .err = try eb.formatOsError(gpa, err) };
        };
        errdefer sys.close(fd);
        if (linux.errno(linux.syscall2(.fchmod, @as(usize, @intCast(fd)), @as(usize, 0o600))) != .SUCCESS) {
            return .{ .err = try gpa.dupe(u8, "cannot restrict metrics lock mode") };
        }

        const lock_ex: i32 = 2; // Linux LOCK_EX
        _ = sys.call(linux.flock, .{ fd, lock_ex }) catch |err| {
            return .{ .err = try eb.formatOsError(gpa, err) };
        };
        return .{ .ok = .{ .path = path, .lock_fd = fd } };
    }

    fn deinit(self: *MetricsGuard) void {
        sys.close(self.lock_fd);
    }

    fn write(self: *const MetricsGuard, gpa: Allocator, repository: []const u8, facts: *const Facts) !?[]u8 {
        const previous = try previousPublish(gpa, self.path, repository);
        const published = facts.published_at_seconds orelse previous;
        const body = try prometheus(gpa, repository, facts, published);
        defer gpa.free(body);
        return eb.writeAtomic(gpa, self.path, body);
    }
};

const fsx_cwd = zc.fsx.cwd;

const ExecEnv = struct {
    env: env_mod.Env,
    envp: env_mod.Envp,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    installParentSignals();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const all_args = init.args.toSlice(gpa) catch {
        eb.logLine("eb-cvmfs: out of memory");
        return 2;
    };
    const raw_args = gpa.alloc([]const u8, if (all_args.len > 1) all_args.len - 1 else 0) catch {
        eb.logLine("eb-cvmfs: out of memory");
        return 2;
    };
    for (raw_args, 0..) |*slot, i| slot.* = all_args[i + 1];

    const exec_env: ExecEnv = .{
        .env = env_mod.Env.fromEnvp(init.environ.block.slice.ptr),
        .envp = init.environ.block.slice.ptr,
    };

    var args = switch (parse(gpa, raw_args) catch {
        eb.logLine("eb-cvmfs: out of memory");
        return 2;
    }) {
        .ok => |a| a,
        .exit_zero => return 0,
        .err => |msg| {
            eb.logPrint("eb-cvmfs: {s}", .{msg});
            return 2;
        },
    };
    defer args.deinit(gpa);

    var metrics_opt: ?MetricsGuard = null;
    if (args.metrics_file) |mf| {
        switch (MetricsGuard.init(gpa, mf) catch {
            eb.logLine("eb-cvmfs: out of memory");
            return 2;
        }) {
            .ok => |g| metrics_opt = g,
            .err => |msg| {
                eb.logPrint("eb-cvmfs: cannot prepare metrics {s}: {s}", .{ mf, msg });
                return eb.usage_exit;
            },
        }
    }
    defer if (metrics_opt) |*g| g.deinit();

    if (fatalSig() != 0) return signalExit(fatalSig());

    var facts: Facts = .{};
    const code: u8 = switch (run(gpa, &args, &facts, exec_env) catch {
        eb.logLine("eb-cvmfs: out of memory");
        return 2;
    }) {
        .ok => |c| c,
        .err => |msg| blk: {
            eb.logPrint("eb-cvmfs: {s}", .{msg});
            break :blk 2;
        },
        .transaction_open => |msg| blk: {
            eb.logPrint("eb-cvmfs: {s}", .{msg});
            break :blk transaction_open_exit;
        },
    };
    facts.exit_code = code;

    if (metrics_opt) |*g| {
        if (g.write(gpa, args.repository, &facts) catch {
            eb.logLine("eb-cvmfs: out of memory");
            return if (code == 0) 1 else code;
        }) |err_msg| {
            eb.logPrint("eb-cvmfs: cannot write metrics {s}: {s}", .{ g.path, err_msg });
            if (code == 0) return 1;
        }
    }
    return code;
}

const ParseResult = union(enum) {
    ok: Args,
    exit_zero,
    err: []u8,
};

fn parse(gpa: Allocator, words: []const []const u8) !ParseResult {
    var args: Args = .{};
    var repository: ?[]const u8 = null;
    var after_separator = false;
    var i: usize = 0;

    while (i < words.len) {
        const raw = words[i];
        i += 1;

        if (after_separator) {
            const text = switch (try eb.osToString(gpa, raw)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            try args.sync.append(gpa, text);
            continue;
        }

        if (eb.splitOsFlagValue(raw)) |fv| {
            if (std.mem.eql(u8, fv.flag, "--metrics-file")) {
                if (args.metrics_file != null) return .{ .err = try gpa.dupe(u8, "--metrics-file may be given only once") };
                if (fv.value.len == 0) return .{ .err = try gpa.dupe(u8, "--metrics-file PATH must not be empty") };
                if (std.mem.eql(u8, fv.value, "--")) return .{ .err = try gpa.dupe(u8, "--metrics-file requires PATH") };
                args.metrics_file = fv.value;
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--archive-manifest")) {
                if (args.archive_manifest != null) return .{ .err = try gpa.dupe(u8, "`--archive-manifest` was given twice") };
                if (fv.value.len == 0 or std.mem.eql(u8, fv.value, "--")) {
                    return .{ .err = try gpa.dupe(u8, "`--archive-manifest` needs a path") };
                }
                args.archive_manifest = fv.value;
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--tag")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (args.tag != null) return .{ .err = try gpa.dupe(u8, "`--tag` may be given only once") };
                if (val.len == 0) return .{ .err = try gpa.dupe(u8, "`--tag` must not be empty") };
                args.tag = val;
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--tag-description")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (args.tag_description != null) return .{ .err = try gpa.dupe(u8, "`--tag-description` may be given only once") };
                if (val.len == 0) return .{ .err = try gpa.dupe(u8, "`--tag-description` must not be empty") };
                args.tag_description = val;
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--verify-cmd")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (args.verify_cmd != null) return .{ .err = try gpa.dupe(u8, "`--verify-cmd` may be given only once") };
                args.verify_cmd = val;
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--sync-timeout")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (try setTimeout(gpa, &args.sync_timeout_secs, "--sync-timeout", val)) |e| return .{ .err = e };
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--verify-timeout")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (try setTimeout(gpa, &args.verify_timeout_secs, "--verify-timeout", val)) |e| return .{ .err = e };
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--publish-timeout")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (try setTimeout(gpa, &args.publish_timeout_secs, "--publish-timeout", val)) |e| return .{ .err = e };
                continue;
            }
            if (std.mem.eql(u8, fv.flag, "--check-timeout")) {
                const val = switch (try eb.osToString(gpa, fv.value)) {
                    .ok => |s| s,
                    .err => |e| return .{ .err = e },
                };
                if (try setTimeout(gpa, &args.check_timeout_secs, "--check-timeout", val)) |e| return .{ .err = e };
                continue;
            }
        }

        const word = switch (try eb.osToString(gpa, raw)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };

        if (std.mem.eql(u8, word, "-h") or std.mem.eql(u8, word, "--help")) {
            if (try eb.writeStdoutChecked(gpa, help_text)) |e| return .{ .err = e };
            return .exit_zero;
        }
        if (std.mem.eql(u8, word, "-V") or std.mem.eql(u8, word, "--version")) {
            const ver = "eb-cvmfs " ++ build_options.version ++ "\n";
            if (try eb.writeStdoutChecked(gpa, ver)) |e| return .{ .err = e };
            return .exit_zero;
        }
        if (std.mem.eql(u8, word, "--check")) {
            args.check = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--abort-stale")) {
            args.abort_stale = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--dry-run")) {
            args.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--metrics-file")) {
            if (args.metrics_file != null) return .{ .err = try gpa.dupe(u8, "--metrics-file may be given only once") };
            const path = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "--metrics-file requires PATH") };
            args.metrics_file = path;
            continue;
        }
        if (std.mem.eql(u8, word, "--tag")) {
            if (args.tag != null) return .{ .err = try gpa.dupe(u8, "`--tag` may be given only once") };
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--tag` requires NAME") };
            const name = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (name.len == 0) return .{ .err = try gpa.dupe(u8, "`--tag` must not be empty") };
            args.tag = name;
            continue;
        }
        if (std.mem.eql(u8, word, "--tag-description")) {
            if (args.tag_description != null) return .{ .err = try gpa.dupe(u8, "`--tag-description` may be given only once") };
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--tag-description` requires TEXT") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (text.len == 0) return .{ .err = try gpa.dupe(u8, "`--tag-description` must not be empty") };
            args.tag_description = text;
            continue;
        }
        if (std.mem.eql(u8, word, "--verify-cmd")) {
            if (args.verify_cmd != null) return .{ .err = try gpa.dupe(u8, "`--verify-cmd` may be given only once") };
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--verify-cmd` requires CMD") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            args.verify_cmd = text;
            continue;
        }
        if (std.mem.eql(u8, word, "--sync-timeout")) {
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--sync-timeout` requires SEC") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (try setTimeout(gpa, &args.sync_timeout_secs, "--sync-timeout", text)) |e| return .{ .err = e };
            continue;
        }
        if (std.mem.eql(u8, word, "--verify-timeout")) {
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--verify-timeout` requires SEC") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (try setTimeout(gpa, &args.verify_timeout_secs, "--verify-timeout", text)) |e| return .{ .err = e };
            continue;
        }
        if (std.mem.eql(u8, word, "--publish-timeout")) {
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--publish-timeout` requires SEC") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (try setTimeout(gpa, &args.publish_timeout_secs, "--publish-timeout", text)) |e| return .{ .err = e };
            continue;
        }
        if (std.mem.eql(u8, word, "--check-timeout")) {
            const raw_val = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--check-timeout` requires SEC") };
            const text = switch (try eb.osToString(gpa, raw_val)) {
                .ok => |s| s,
                .err => |e| return .{ .err = e },
            };
            if (try setTimeout(gpa, &args.check_timeout_secs, "--check-timeout", text)) |e| return .{ .err = e };
            continue;
        }
        if (std.mem.eql(u8, word, "--archive-manifest")) {
            if (args.archive_manifest != null) return .{ .err = try gpa.dupe(u8, "`--archive-manifest` was given twice") };
            const path = takeSeparateOsValue(words, &i) orelse
                return .{ .err = try gpa.dupe(u8, "`--archive-manifest` needs a path") };
            args.archive_manifest = path;
            continue;
        }
        if (std.mem.eql(u8, word, "--")) {
            after_separator = true;
            continue;
        }
        if (std.mem.startsWith(u8, word, "-")) {
            return .{ .err = try std.fmt.allocPrint(gpa, "does not know `{s}`", .{word}) };
        }
        if (repository == null) {
            repository = word;
            continue;
        }
        return .{ .err = try gpa.dupe(u8, "put `--` between REPOSITORY and the sync command") };
    }

    const repo = repository orelse return .{ .err = try gpa.dupe(u8, "REPOSITORY is required") };
    if (repo.len == 0) return .{ .err = try gpa.dupe(u8, "REPOSITORY must not be empty") };
    if (args.sync.items.len == 0) return .{ .err = try gpa.dupe(u8, "a sync command is required after `--`") };
    if (args.tag_description != null and args.tag == null) {
        return .{ .err = try gpa.dupe(u8, "`--tag-description` requires `--tag`") };
    }
    if (args.verify_timeout_secs != null and args.verify_cmd == null) {
        return .{ .err = try gpa.dupe(u8, "`--verify-timeout` requires `--verify-cmd`") };
    }
    if (args.check_timeout_secs != null and !args.check) {
        return .{ .err = try gpa.dupe(u8, "`--check-timeout` requires `--check`") };
    }
    args.repository = repo;
    return .{ .ok = args };
}

fn takeSeparateOsValue(words: []const []const u8, idx: *usize) ?[]const u8 {
    if (idx.* >= words.len) return null;
    const val = words[idx.*];
    idx.* += 1;
    if (val.len == 0 or std.mem.startsWith(u8, val, "--")) return null;
    return val;
}

fn setTimeout(gpa: Allocator, slot: *?u64, option: []const u8, value: []const u8) !?[]u8 {
    if (slot.* != null) {
        return try std.fmt.allocPrint(gpa, "`{s}` may be given only once", .{option});
    }
    // Rust's `u64::from_str` rejects signs (actually `+` is accepted by Rust's parse::<u64>,
    // wait: standard positive integer: check ASCII digits / optional leading `+`?).
    // Actually reject non-digits or 0; Rust rejects `-`, whitespace, non-digits.
    if (value.len == 0) {
        return try std.fmt.allocPrint(gpa, "`{s}` SEC must be a positive integer", .{option});
    }
    for (value) |b| {
        if (b < '0' or b > '9') {
            return try std.fmt.allocPrint(gpa, "`{s}` SEC must be a positive integer", .{option});
        }
    }
    const seconds = std.fmt.parseInt(u64, value, 10) catch |err| switch (err) {
        error.Overflow => return try std.fmt.allocPrint(gpa, "`{s}` SEC must be a positive integer", .{option}),
        error.InvalidCharacter => return try std.fmt.allocPrint(gpa, "`{s}` SEC must be a positive integer", .{option}),
    };
    if (seconds == 0) {
        return try std.fmt.allocPrint(gpa, "`{s}` SEC must be a positive integer", .{option});
    }
    if (seconds > max_timeout_seconds) {
        return try std.fmt.allocPrint(gpa, "`{s}` SEC is too large", .{option});
    }
    slot.* = seconds;
    return null;
}

fn previousPublish(gpa: Allocator, path: []const u8, repository: []const u8) !?f64 {
    const text = eb.readTextFile(gpa, path, 4 * 1024 * 1024) catch return null;
    defer gpa.free(text);
    const esc = try escapeLabel(gpa, repository);
    defer gpa.free(esc);
    const prefix = try std.fmt.allocPrint(gpa, "eb_cvmfs_last_publish_timestamp_seconds{{repository=\"{s}\"}} ", .{esc});
    defer gpa.free(prefix);

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, prefix)) {
            const val_str = line[prefix.len..];
            if (std.fmt.parseFloat(f64, val_str)) |v| {
                if (std.math.isFinite(v)) return v;
            } else |_| {}
        }
    }
    return null;
}

fn prometheus(gpa: Allocator, repository: []const u8, facts: *const Facts, published: ?f64) ![]u8 {
    const esc = try escapeLabel(gpa, repository);
    defer gpa.free(esc);
    const label = try std.fmt.allocPrint(gpa, "repository=\"{s}\"", .{esc});
    defer gpa.free(label);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try metric(
        gpa,
        &out,
        "eb_cvmfs_last_result",
        "Whether the latest invocation succeeded: 1 for success and 0 otherwise.",
        label,
        if (facts.exit_code == 0) "1" else "0",
    );

    var num_buf: [64]u8 = undefined;
    const exit_str = std.fmt.bufPrint(&num_buf, "{d}", .{facts.exit_code}) catch unreachable;
    try metric(
        gpa,
        &out,
        "eb_cvmfs_exit_code",
        "Exit code of the latest invocation.",
        label,
        exit_str,
    );

    if (published) |ts| {
        const ts_str = formatFloat(&num_buf, ts);
        try metric(
            gpa,
            &out,
            "eb_cvmfs_last_publish_timestamp_seconds",
            "Unix timestamp of the latest successful publish known in this file.",
            label,
            ts_str,
        );
    }

    if (facts.transaction_duration_seconds) |dur| {
        const dur_str = formatFloat(&num_buf, dur);
        try metric(
            gpa,
            &out,
            "eb_cvmfs_last_transaction_duration_seconds",
            "Duration from transaction start through completed publish or abort.",
            label,
            dur_str,
        );
    }

    const aborts_str = std.fmt.bufPrint(&num_buf, "{d}", .{facts.aborts}) catch unreachable;
    try metric(
        gpa,
        &out,
        "eb_cvmfs_aborts",
        "Abort commands started by the latest invocation.",
        label,
        aborts_str,
    );

    if (facts.timed_out) |phase| {
        const phase_label = try std.fmt.allocPrint(gpa, "{s},phase=\"{s}\"", .{ label, phase });
        defer gpa.free(phase_label);
        try metric(
            gpa,
            &out,
            "eb_cvmfs_timeout",
            "Whether the latest invocation timed out, labelled by phase.",
            phase_label,
            "1",
        );
    }

    return out.toOwnedSlice(gpa);
}

fn formatFloat(buf: *[64]u8, value: f64) []const u8 {
    // Match Rust `f64::to_string()` for normal non-negative timestamps/durations:
    // shortest decimal representation (no unnecessary trailing `.0`).
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
}

fn metric(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    help: []const u8,
    label: []const u8,
    value: []const u8,
) !void {
    if (out.items.len > 0) try out.append(gpa, '\n');
    const line = try std.fmt.allocPrint(
        gpa,
        "# HELP {s} {s}\n# TYPE {s} gauge\n{s}{{{s}}} {s}\n",
        .{ name, help, name, name, label, value },
    );
    defer gpa.free(line);
    try out.appendSlice(gpa, line);
}

fn escapeLabel(gpa: Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (value) |c| {
        switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '"' => try out.appendSlice(gpa, "\\\""),
            else => try out.append(gpa, c),
        }
    }
    return out.toOwnedSlice(gpa);
}

const RunResult = union(enum) {
    ok: u8,
    err: []u8,
    transaction_open: []u8,
};

fn run(gpa: Allocator, args: *const Args, facts: *Facts, env: ExecEnv) !RunResult {
    if (args.archive_manifest) |manifest_path| {
        switch (try archive_manifest.check(gpa, manifest_path)) {
            .ok => {},
            .err => |msg| return .{ .err = msg },
        }
    }

    var verify_opt: ?VerifyCommand = null;
    defer if (verify_opt) |v| v.deinit(gpa);
    if (args.verify_cmd) |vc| {
        switch (try parseVerifyCommand(gpa, vc)) {
            .ok => |parsed| verify_opt = parsed,
            .err => |msg| return .{ .err = msg },
        }
    }

    if (args.dry_run) {
        var plan: std.ArrayList(u8) = .empty;
        defer plan.deinit(gpa);
        try plan.appendSlice(gpa, "cvmfs_server list\n");
        const tx_cmd = try displayCommand(gpa, &.{ "cvmfs_server", "transaction", args.repository });
        defer gpa.free(tx_cmd);
        try plan.appendSlice(gpa, tx_cmd);
        try plan.append(gpa, '\n');

        const sync_cmd = try displayCommand(gpa, args.sync.items);
        defer gpa.free(sync_cmd);
        try plan.appendSlice(gpa, sync_cmd);
        try plan.append(gpa, '\n');

        if (verify_opt) |vc| {
            const v_cmd = try displayVerifyCommand(gpa, vc);
            defer gpa.free(v_cmd);
            try plan.appendSlice(gpa, v_cmd);
            try plan.append(gpa, '\n');
        }

        const pub_cmd = try displayPublishCommand(gpa, args);
        defer gpa.free(pub_cmd);
        try plan.appendSlice(gpa, pub_cmd);
        try plan.append(gpa, '\n');

        if (args.check) {
            const chk_cmd = try displayCommand(gpa, &.{ "cvmfs_server", "check", args.repository });
            defer gpa.free(chk_cmd);
            try plan.appendSlice(gpa, chk_cmd);
            try plan.append(gpa, '\n');
        }

        const failure = if (verify_opt != null) "sync or verification failure" else "sync failure";
        const abort_cmd = try displayCommand(gpa, &.{ "cvmfs_server", "abort", "-f", args.repository });
        defer gpa.free(abort_cmd);
        const footer = try std.fmt.allocPrint(gpa, "# on {s}: {s}\n", .{ failure, abort_cmd });
        defer gpa.free(footer);
        try plan.appendSlice(gpa, footer);

        if (try eb.writeStdoutChecked(gpa, plan.items)) |e| return .{ .err = e };
        return .{ .ok = 0 };
    }

    // 1. `cvmfs_server list` (captured stdout + stderr)
    const listed = switch (try runCaptured(gpa, &.{ "cvmfs_server", "list" }, env, server_op_timeout_secs)) {
        .ok => |out| out,
        .start_err => |se| return .{ .err = try startError(gpa, "cvmfs_server list", se.errno) },
        .timed_out, .unkillable => return .{ .err = try gpa.dupe(u8, "cvmfs_server list timed out") },
        .lost_child => return .{ .err = try gpa.dupe(u8, "cvmfs_server list result lost") },
        .signaled => |sig| return .{ .ok = signalExit(sig) },
    };
    defer {
        gpa.free(listed.stdout);
        gpa.free(listed.stderr);
    }
    if (!listed.status.success()) {
        if (linux.W.IFSIGNALED(listed.status.raw)) return .{ .ok = listed.status.exitCode() };
        return .{ .err = try commandError(gpa, "cvmfs_server list", listed.status, listed.stderr) };
    }
    if (repositoryInTransaction(listed.stdout, args.repository)) {
        if (!args.abort_stale) {
            return .{ .err = try std.fmt.allocPrint(gpa, "repository `{s}` is already in a transaction", .{args.repository}) };
        }
        if (!try runAbort(gpa, args.repository, facts, env)) {
            return .{ .err = try std.fmt.allocPrint(gpa, "repository `{s}` is already in a transaction and abort failed", .{args.repository}) };
        }
    }

    // 2. `cvmfs_server transaction REPOSITORY`
    const transaction_started = eb.monotonicNs();
    switch (try runInherited(gpa, &.{ "cvmfs_server", "transaction", args.repository }, server_op_timeout_secs, env)) {
        .exited => |st| {
            if (!st.success()) return .{ .ok = st.exitCode() };
        },
        .timed_out, .unkillable => {
            timeoutMessage("transaction", server_op_timeout_secs);
            return .{ .transaction_open = try gpa.dupe(u8, "cvmfs_server transaction timed out; rerun with --abort-stale if this repository is in a transaction") };
        },
        .lost_child, .dirty_group => {
            return .{ .transaction_open = try gpa.dupe(u8, "cvmfs_server transaction result lost; rerun with --abort-stale if this repository is in a transaction") };
        },
        .signaled => |sig| return .{ .ok = signalExit(sig) },
        .start_err => |se| return .{ .err = try startError(gpa, "cvmfs_server transaction", se.errno) },
    }

    // 3. Sync command
    const sync_name = try displayCommand(gpa, args.sync.items);
    defer gpa.free(sync_name);
    switch (try runInherited(gpa, args.sync.items, args.sync_timeout_secs, env)) {
        .exited => |st| {
            if (!st.success()) {
                _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                return .{ .ok = st.exitCode() };
            }
        },
        .timed_out, .unkillable => {
            timeoutMessage("sync", args.sync_timeout_secs.?);
            facts.timed_out = "sync";
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = timeout_exit };
        },
        .lost_child, .dirty_group => {
            eb.logLine("eb-cvmfs: sync command did not finish as one reaped process");
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = 1 };
        },
        .signaled => |sig| {
            eb.logPrint("eb-cvmfs: caught signal {d} during sync", .{sig});
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = signalExit(sig) };
        },
        .start_err => |se| {
            const err_str = try eb.formatErrno(gpa, se.errno);
            defer gpa.free(err_str);
            eb.logPrint("eb-cvmfs: cannot start sync command `{s}`: {s}", .{ sync_name, err_str });
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = commandStartExit(se.errno) };
        },
    }

    // 4. Optional verification command
    if (verify_opt) |vc| {
        const verify_name = try displayVerifyCommand(gpa, vc);
        defer gpa.free(verify_name);
        switch (try runInherited(gpa, vc.words, args.verify_timeout_secs, env)) {
            .exited => |st| {
                if (!st.success()) {
                    _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                    return .{ .ok = st.exitCode() };
                }
            },
            .timed_out, .unkillable => {
                timeoutMessage("verification", args.verify_timeout_secs.?);
                facts.timed_out = "verify";
                _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                return .{ .ok = timeout_exit };
            },
            .lost_child, .dirty_group => {
                eb.logLine("eb-cvmfs: verification command did not finish as one reaped process");
                _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                return .{ .ok = 1 };
            },
            .signaled => |sig| {
                eb.logPrint("eb-cvmfs: caught signal {d} during verification", .{sig});
                _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                return .{ .ok = signalExit(sig) };
            },
            .start_err => |se| {
                const err_str = try eb.formatErrno(gpa, se.errno);
                defer gpa.free(err_str);
                eb.logPrint("eb-cvmfs: cannot start verification command `{s}`: {s}", .{ verify_name, err_str });
                _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
                return .{ .ok = commandStartExit(se.errno) };
            },
        }
    }

    // 5. `cvmfs_server publish [-a TAG] [-m DESC] REPOSITORY`
    var pub_argv: std.ArrayList([]const u8) = .empty;
    defer pub_argv.deinit(gpa);
    try pub_argv.appendSlice(gpa, &.{ "cvmfs_server", "publish" });
    if (args.tag) |t| try pub_argv.appendSlice(gpa, &.{ "-a", t });
    if (args.tag_description) |d| try pub_argv.appendSlice(gpa, &.{ "-m", d });
    try pub_argv.append(gpa, args.repository);

    const published = switch (try runInherited(gpa, pub_argv.items, args.publish_timeout_secs, env)) {
        .exited => |st| st,
        .timed_out, .unkillable => {
            timeoutMessage("publish", args.publish_timeout_secs.?);
            facts.timed_out = "publish";
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = timeout_exit };
        },
        .lost_child, .dirty_group => {
            eb.logLine("eb-cvmfs: cvmfs_server publish result lost");
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = 1 };
        },
        .signaled => |sig| {
            _ = try abortRecord(gpa, args.repository, facts, env, transaction_started);
            return .{ .ok = signalExit(sig) };
        },
        .start_err => |se| return .{ .err = try startError(gpa, "cvmfs_server publish", se.errno) },
    };
    facts.transaction_duration_seconds = eb.roundMillisSeconds(eb.monotonicNs() - transaction_started);
    if (!published.success()) return .{ .ok = published.exitCode() };
    facts.published_at_seconds = @as(f64, @floatFromInt(eb.realtimeMs())) / 1000.0;

    if (!args.check) return .{ .ok = 0 };

    // 6. Optional `cvmfs_server check REPOSITORY`
    const checked = switch (try runInherited(gpa, &.{ "cvmfs_server", "check", args.repository }, args.check_timeout_secs, env)) {
        .exited => |st| st,
        .timed_out, .unkillable => {
            timeoutMessage("check", args.check_timeout_secs.?);
            facts.timed_out = "check";
            return .{ .ok = timeout_exit };
        },
        .lost_child, .dirty_group => return .{ .err = try gpa.dupe(u8, "cvmfs_server check result lost") },
        .signaled => |sig| return .{ .ok = signalExit(sig) },
        .start_err => |se| return .{ .err = try startError(gpa, "cvmfs_server check", se.errno) },
    };
    return .{ .ok = checked.exitCode() };
}

fn repositoryInTransaction(output: []const u8, repo: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "in transaction") == null) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
        while (it.next()) |field| {
            const trimmed = trimNonRepoChars(field);
            if (std.mem.eql(u8, trimmed, repo)) return true;
        }
    }
    return false;
}

fn trimNonRepoChars(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and !isRepositoryChar(s[start])) start += 1;
    while (end > start and !isRepositoryChar(s[end - 1])) end -= 1;
    return s[start..end];
}

fn isRepositoryChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

const WaitStatus = struct {
    raw: u32,

    fn success(self: WaitStatus) bool {
        return linux.W.IFEXITED(self.raw) and linux.W.EXITSTATUS(self.raw) == 0;
    }

    fn exitCode(self: WaitStatus) u8 {
        if (linux.W.IFEXITED(self.raw)) {
            return linux.W.EXITSTATUS(self.raw);
        }
        if (linux.W.IFSIGNALED(self.raw)) {
            const sig: u32 = @backingInt(linux.W.TERMSIG(self.raw));
            const code = 128 + sig;
            return if (code <= 255) @intCast(code) else 1;
        }
        return 1;
    }

    fn formatDisplay(self: WaitStatus, gpa: Allocator) ![]u8 {
        if (linux.W.IFEXITED(self.raw)) {
            return std.fmt.allocPrint(gpa, "exit status: {d}", .{linux.W.EXITSTATUS(self.raw)});
        }
        if (linux.W.IFSIGNALED(self.raw)) {
            const sig = linux.W.TERMSIG(self.raw);
            return std.fmt.allocPrint(gpa, "signal: {d}", .{@backingInt(sig)});
        }
        return std.fmt.allocPrint(gpa, "wait status: {d}", .{self.raw});
    }
};

const StartErr = struct { errno: linux.E };

const InheritedResult = union(enum) {
    exited: WaitStatus,
    timed_out,
    unkillable,
    lost_child,
    dirty_group,
    signaled: i32,
    start_err: StartErr,
};

const CapturedOutput = struct {
    status: WaitStatus,
    stdout: []u8,
    stderr: []u8,
};

const CapturedResult = union(enum) {
    ok: CapturedOutput,
    start_err: StartErr,
    timed_out,
    unkillable,
    lost_child,
    signaled: i32,
};

/// Resolve executable path matching POSIX/Rust `Command::new`:
/// if `prog` contains `/`, use as-is; otherwise search `PATH`.
fn resolveProgram(gpa: Allocator, prog: []const u8, env: env_mod.Env) !union(enum) { ok: [:0]u8, err: linux.E } {
    if (prog.len == 0) return .{ .err = .NOENT };
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        return .{ .ok = try gpa.dupeSentinel(u8, prog, 0) };
    }
    const path_val = env.get("PATH") orelse return .{ .err = .NOENT };
    var first_eacces = false;
    var it = std.mem.splitScalar(u8, path_val, ':');
    while (it.next()) |dir| {
        const prefix = if (dir.len == 0) "." else dir;
        const candidate = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ prefix, prog }, 0);
        const rc = linux.access(candidate.ptr, linux.X_OK);
        const e = linux.errno(rc);
        if (e == .SUCCESS) {
            // Make sure it's not a directory before returning it as the chosen PATH match.
            if (zc.fsx.statAt(fsx_cwd, candidate, true)) |st| {
                if (!st.isDir()) return .{ .ok = candidate };
            } else |_| {}
            gpa.free(candidate);
            first_eacces = true;
            continue;
        }
        gpa.free(candidate);
        if (e == .ACCES) first_eacces = true;
    }
    return .{ .err = if (first_eacces) .ACCES else .NOENT };
}

fn buildArgvZ(gpa: Allocator, argv: []const []const u8) !struct { ptrs: [*:null]const ?[*:0]const u8, backing: [][*:0]u8, slice: []?[*:0]const u8 } {
    const backing = try gpa.alloc([*:0]u8, argv.len);
    const slice = try gpa.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |a, idx| {
        const z = try gpa.dupeSentinel(u8, a, 0);
        backing[idx] = z.ptr;
        slice[idx] = z.ptr;
    }
    slice[argv.len] = null;
    return .{ .ptrs = @ptrCast(slice.ptr), .backing = backing, .slice = slice };
}

fn makeCloexecPipe() !([2]sys.fd_t) {
    var fds: [2]sys.fd_t = undefined;
    const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (linux.errno(rc) != .SUCCESS) return error.PipeFailed;
    return fds;
}

fn runCaptured(gpa: Allocator, argv: []const []const u8, env: ExecEnv, timeout_secs: u64) !CapturedResult {
    const prog_z = switch (try resolveProgram(gpa, argv[0], env.env)) {
        .ok => |p| p,
        .err => |e| return .{ .start_err = .{ .errno = e } },
    };
    defer gpa.free(prog_z);

    const c_argv = try buildArgvZ(gpa, argv);
    defer {
        for (c_argv.backing) |p| gpa.free(std.mem.span(p));
        gpa.free(c_argv.backing);
        gpa.free(c_argv.slice);
    }

    const out_pipe = makeCloexecPipe() catch return .{ .start_err = .{ .errno = .MFILE } };
    const err_pipe = makeCloexecPipe() catch {
        sys.close(out_pipe[0]);
        sys.close(out_pipe[1]);
        return .{ .start_err = .{ .errno = .MFILE } };
    };
    const exec_pipe = makeCloexecPipe() catch {
        sys.close(out_pipe[0]);
        sys.close(out_pipe[1]);
        sys.close(err_pipe[0]);
        sys.close(err_pipe[1]);
        return .{ .start_err = .{ .errno = .MFILE } };
    };

    const parent_pid = linux.syscall0(.getpid);
    const pid_rc = linux.fork();
    const fork_e = linux.errno(pid_rc);
    if (fork_e != .SUCCESS) {
        sys.close(out_pipe[0]);
        sys.close(out_pipe[1]);
        sys.close(err_pipe[0]);
        sys.close(err_pipe[1]);
        sys.close(exec_pipe[0]);
        sys.close(exec_pipe[1]);
        return .{ .start_err = .{ .errno = fork_e } };
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        childPrepare(parent_pid, exec_pipe[1], true);
        _ = linux.dup2(out_pipe[1], 1);
        _ = linux.dup2(err_pipe[1], 2);
        const exec_rc = linux.execve(prog_z.ptr, c_argv.ptrs, env.envp);
        const e_code: i32 = @intCast(@backingInt(linux.errno(exec_rc)));
        const bytes = std.mem.asBytes(&e_code);
        _ = linux.write(exec_pipe[1], bytes.ptr, bytes.len);
        linux.exit_group(127);
    }

    _ = linux.syscall2(.setpgid, @as(usize, @intCast(pid)), @as(usize, @intCast(pid)));
    const pinned = pidfdOpen(pid);
    defer if (pinned) |pfd| sys.close(pfd);
    const old_fg = ttySetForeground(pid);
    defer if (old_fg) |old| ttyRestore(old);

    sys.close(out_pipe[1]);
    sys.close(err_pipe[1]);
    sys.close(exec_pipe[1]);
    defer sys.close(out_pipe[0]);
    defer sys.close(err_pipe[0]);
    defer sys.close(exec_pipe[0]);

    var exec_errno: i32 = 0;
    switch (readAllBytes(exec_pipe[0], std.mem.asBytes(&exec_errno))) {
        .signaled => {
            abandonChild(pid, pinned);
            return .{ .signaled = fatalSig() };
        },
        .n => |exec_n| {
            if (exec_n == @sizeOf(i32)) {
                switch (waitpidBlocking(pid)) {
                    .signaled => {
                        abandonChild(pid, pinned);
                        return .{ .signaled = fatalSig() };
                    },
                    .exited, .failed => {},
                }
                return .{ .start_err = .{ .errno = @fromBackingInt(@intCast(@as(u16, @intCast(exec_errno)))) } };
            }
        },
    }

    var stdout_buf: std.ArrayList(u8) = .empty;
    errdefer stdout_buf.deinit(gpa);
    var stderr_buf: std.ArrayList(u8) = .empty;
    errdefer stderr_buf.deinit(gpa);

    var out_open = true;
    var err_open = true;
    var tmp: [8192]u8 = undefined;
    const deadline = eb.monotonicNs() + @as(i128, timeout_secs) * 1_000_000_000;
    while (out_open or err_open) {
        if (fatalSig() != 0) {
            stdout_buf.deinit(gpa);
            stderr_buf.deinit(gpa);
            abandonChild(pid, pinned);
            return .{ .signaled = fatalSig() };
        }
        if (eb.monotonicNs() >= deadline) {
            stdout_buf.deinit(gpa);
            stderr_buf.deinit(gpa);
            if (!terminateGroup(pid, pinned)) return .unkillable;
            return .timed_out;
        }
        var pfds: [2]linux.pollfd = undefined;
        var nfds: usize = 0;
        if (out_open) {
            pfds[nfds] = .{ .fd = out_pipe[0], .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (err_open) {
            pfds[nfds] = .{ .fd = err_pipe[0], .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        const remaining = deadline - eb.monotonicNs();
        var ms_128: i128 = @divFloor(remaining, 1_000_000);
        if (ms_128 < 1) ms_128 = 1;
        if (ms_128 > std.math.maxInt(i32)) ms_128 = std.math.maxInt(i32);
        const prc = linux.poll(&pfds, nfds, @intCast(ms_128));
        const pe = linux.errno(prc);
        if (pe == .INTR) continue;
        if (pe != .SUCCESS) {
            sleepNs(10 * 1_000_000);
            continue;
        }
        if (prc == 0) continue;
        for (pfds[0..nfds]) |p| {
            if (p.revents == 0) continue;
            const n_rc = linux.read(p.fd, &tmp, tmp.len);
            const re = linux.errno(n_rc);
            if (re == .INTR) continue;
            if (re != .SUCCESS or n_rc == 0) {
                if (p.fd == out_pipe[0]) out_open = false else err_open = false;
                continue;
            }
            if (p.fd == out_pipe[0]) {
                try stdout_buf.appendSlice(gpa, tmp[0..n_rc]);
            } else {
                try stderr_buf.appendSlice(gpa, tmp[0..n_rc]);
            }
        }
    }

    switch (waitpidBlocking(pid)) {
        .exited => |st| return .{ .ok = .{
            .status = st,
            .stdout = try stdout_buf.toOwnedSlice(gpa),
            .stderr = try stderr_buf.toOwnedSlice(gpa),
        } },
        .failed => {
            stdout_buf.deinit(gpa);
            stderr_buf.deinit(gpa);
            return .lost_child;
        },
        .signaled => {
            stdout_buf.deinit(gpa);
            stderr_buf.deinit(gpa);
            abandonChild(pid, pinned);
            return .{ .signaled = fatalSig() };
        },
    }
}

fn runInherited(gpa: Allocator, argv: []const []const u8, timeout_secs: ?u64, env: ExecEnv) !InheritedResult {
    const prog_z = switch (try resolveProgram(gpa, argv[0], env.env)) {
        .ok => |p| p,
        .err => |e| return .{ .start_err = .{ .errno = e } },
    };
    defer gpa.free(prog_z);

    const c_argv = try buildArgvZ(gpa, argv);
    defer {
        for (c_argv.backing) |p| gpa.free(std.mem.span(p));
        gpa.free(c_argv.backing);
        gpa.free(c_argv.slice);
    }

    const exec_pipe = makeCloexecPipe() catch return .{ .start_err = .{ .errno = .MFILE } };

    const own_group = timeout_secs != null;
    const parent_pid = linux.syscall0(.getpid);
    const pid_rc = linux.fork();
    const fork_e = linux.errno(pid_rc);
    if (fork_e != .SUCCESS) {
        sys.close(exec_pipe[0]);
        sys.close(exec_pipe[1]);
        return .{ .start_err = .{ .errno = fork_e } };
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        childPrepare(parent_pid, exec_pipe[1], own_group);
        const exec_rc = linux.execve(prog_z.ptr, c_argv.ptrs, env.envp);
        const e_code: i32 = @intCast(@backingInt(linux.errno(exec_rc)));
        const bytes = std.mem.asBytes(&e_code);
        _ = linux.write(exec_pipe[1], bytes.ptr, bytes.len);
        linux.exit_group(127);
    }

    if (own_group) {
        _ = linux.syscall2(.setpgid, @as(usize, @intCast(pid)), @as(usize, @intCast(pid)));
    }
    const pinned = pidfdOpen(pid);
    defer if (pinned) |pfd| sys.close(pfd);

    sys.close(exec_pipe[1]);
    defer sys.close(exec_pipe[0]);

    var exec_errno: i32 = 0;
    switch (readAllBytes(exec_pipe[0], std.mem.asBytes(&exec_errno))) {
        .signaled => {
            abandonChild(pid, pinned);
            return .{ .signaled = fatalSig() };
        },
        .n => |exec_n| {
            if (exec_n == @sizeOf(i32)) {
                switch (waitpidBlocking(pid)) {
                    .signaled => {
                        abandonChild(pid, pinned);
                        return .{ .signaled = fatalSig() };
                    },
                    .exited, .failed => {},
                }
                return .{ .start_err = .{ .errno = @fromBackingInt(@intCast(@as(u16, @intCast(exec_errno)))) } };
            }
        },
    }

    const t_secs = timeout_secs orelse {
        switch (waitpidBlocking(pid)) {
            .exited => |st| return finishLeader(st, pid, pinned),
            .failed => return .lost_child,
            .signaled => {
                abandonChild(pid, pinned);
                return .{ .signaled = fatalSig() };
            },
        }
    };

    const deadline = eb.monotonicNs() + @as(i128, t_secs) * 1_000_000_000;
    while (true) {
        if (fatalSig() != 0) {
            abandonChild(pid, pinned);
            return .{ .signaled = fatalSig() };
        }
        switch (tryWaitpid(pid)) {
            .exited => |st| return finishLeader(st, pid, pinned),
            .failed => return .lost_child,
            .running => {},
        }
        const now = eb.monotonicNs();
        if (now >= deadline) {
            switch (tryWaitpid(pid)) {
                .exited => |st| return finishLeader(st, pid, pinned),
                .failed => return .lost_child,
                .running => {},
            }
            if (!terminateGroup(pid, pinned)) return .unkillable;
            return .timed_out;
        }
        const remaining_ns = deadline - now;
        if (pinned) |pfd| {
            _ = pidfdWaitExit(pfd, remaining_ns);
            continue;
        }
        sleepNs(@min(remaining_ns, 10 * 1_000_000));
    }
}

fn pidfdOpen(pid: linux.pid_t) ?sys.fd_t {
    const rc = linux.syscall2(.pidfd_open, @as(usize, @intCast(pid)), 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: sys.fd_t = @intCast(rc);
    // F_SETFD=2, FD_CLOEXEC=1. The pidfd must not survive exec.
    _ = linux.syscall3(.fcntl, @as(usize, @intCast(fd)), 2, 1);
    return fd;
}

fn pidfdSend(pfd: sys.fd_t, sig: usize) void {
    _ = linux.syscall4(.pidfd_send_signal, @as(usize, @intCast(pfd)), sig, 0, 0);
}

fn pidfdWaitExit(pfd: sys.fd_t, timeout_ns: i128) bool {
    const deadline = eb.monotonicNs() + timeout_ns;
    var entry: [1]linux.pollfd = .{.{
        .fd = pfd,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    while (true) {
        if (fatalSig() != 0) return false;
        const remaining = deadline - eb.monotonicNs();
        const ms: i32 = if (remaining <= 0) 0 else blk: {
            var ms_128 = @divFloor(remaining, 1_000_000);
            if (ms_128 < 1) ms_128 = 1;
            if (ms_128 > std.math.maxInt(i32)) break :blk std.math.maxInt(i32);
            break :blk @intCast(ms_128);
        };
        const rc = linux.poll(&entry, 1, ms);
        const e = linux.errno(rc);
        if (e == .SUCCESS and rc > 0) return true;
        if (e == .SUCCESS) return false;
        if (e == .INTR) {
            if (fatalSig() != 0 or eb.monotonicNs() >= deadline) return false;
            continue;
        }
        const left = deadline - eb.monotonicNs();
        if (left > 0) sleepNs(left);
        return false;
    }
}

fn terminateGroup(pid: linux.pid_t, pidfd: ?sys.fd_t) bool {
    if (pidfd) |pfd| {
        pidfdSend(pfd, @backingInt(linux.SIG.TERM));
        _ = linux.kill(-pid, linux.SIG.TERM);
        _ = pidfdWaitExit(pfd, termination_grace_ns);
        pidfdSend(pfd, @backingInt(linux.SIG.KILL));
        _ = linux.kill(-pid, linux.SIG.KILL);
        return reapBounded(pid);
    }
    switch (tryWaitpid(pid)) {
        .exited => return true,
        .failed => return false,
        .running => {
            _ = linux.kill(pid, linux.SIG.KILL);
            return reapBounded(pid);
        },
    }
}

fn reapBounded(pid: linux.pid_t) bool {
    const deadline = eb.monotonicNs() + unkillable_grace_ns;
    while (true) {
        switch (tryWaitpid(pid)) {
            .exited => return true,
            .failed => return false,
            .running => {
                if (eb.monotonicNs() >= deadline) return false;
                sleepNs(@min(deadline - eb.monotonicNs(), 10 * 1_000_000));
            },
        }
    }
}

fn abandonChild(pid: linux.pid_t, pidfd: ?sys.fd_t) void {
    const sig = fatalSig();
    if (pidfd) |pfd| {
        if (sig != 0) pidfdSend(pfd, @intCast(sig));
        pidfdSend(pfd, @backingInt(linux.SIG.KILL));
        _ = linux.kill(-pid, linux.SIG.KILL);
        _ = reapBounded(pid);
        return;
    }
    switch (tryWaitpid(pid)) {
        .running => {
            _ = linux.kill(pid, linux.SIG.KILL);
            _ = reapBounded(pid);
        },
        .exited, .failed => {},
    }
}

fn finishLeader(st: WaitStatus, pid: linux.pid_t, pidfd: ?sys.fd_t) InheritedResult {
    if (pidfd != null) {
        const probe = linux.kill(-pid, @fromBackingInt(@intCast(0)));
        const e = linux.errno(probe);
        if (e == .SUCCESS) {
            _ = linux.kill(-pid, linux.SIG.KILL);
            if (st.success()) return .dirty_group;
        } else if (e == .PERM and st.success()) {
            return .dirty_group;
        }
    }
    return .{ .exited = st };
}

fn sleepNs(ns: i128) void {
    if (ns <= 0) return;
    var req: linux.timespec = .{
        .sec = @intCast(@divFloor(ns, 1_000_000_000)),
        .nsec = @intCast(@mod(ns, 1_000_000_000)),
    };
    var rem: linux.timespec = undefined;
    while (true) {
        const rc = linux.nanosleep(&req, &rem);
        if (linux.errno(rc) != .INTR) break;
        req = rem;
    }
}

const PipeRead = union(enum) { n: usize, signaled };

fn readAllBytes(fd: sys.fd_t, buf: []u8) PipeRead {
    var off: usize = 0;
    while (off < buf.len) {
        if (fatalSig() != 0) return .signaled;
        const rc = linux.read(fd, buf[off..].ptr, buf.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS or rc == 0) break;
        off += rc;
    }
    return .{ .n = off };
}

const Reap = union(enum) {
    exited: WaitStatus,
    failed: linux.E,
    signaled,
};

fn waitpidBlocking(pid: linux.pid_t) Reap {
    var status: i32 = 0;
    while (true) {
        if (fatalSig() != 0) return .signaled;
        const rc = linux.waitpid(pid, &status, 0);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return .{ .failed = e };
        return .{ .exited = .{ .raw = @bitCast(status) } };
    }
}

const PollChild = union(enum) {
    exited: WaitStatus,
    running,
    failed: linux.E,
};

fn tryWaitpid(pid: linux.pid_t) PollChild {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e == .SUCCESS and rc == 0) return .running;
        if (e != .SUCCESS) return .{ .failed = e };
        return .{ .exited = .{ .raw = @bitCast(status) } };
    }
}

fn timeoutMessage(phase: []const u8, secs: u64) void {
    const t_unit = if (secs == 1) "second" else "seconds";
    const g_unit = if (termination_grace_secs == 1) "second" else "seconds";
    eb.logPrint(
        "eb-cvmfs: {s} command timed out after {d} {s}; sent TERM, waited {d} {s}, then sent KILL",
        .{ phase, secs, t_unit, termination_grace_secs, g_unit },
    );
}

fn runAbort(gpa: Allocator, repository: []const u8, facts: *Facts, env: ExecEnv) !bool {
    switch (try runInherited(gpa, &.{ "cvmfs_server", "abort", "-f", repository }, server_op_timeout_secs, env)) {
        .exited => |st| {
            facts.aborts = 1;
            if (!st.success()) {
                const disp = try st.formatDisplay(gpa);
                defer gpa.free(disp);
                eb.logPrint("eb-cvmfs: cvmfs_server abort failed with {s}", .{disp});
                return false;
            }
            return true;
        },
        .timed_out, .unkillable => {
            facts.aborts = 1;
            eb.logLine("eb-cvmfs: cvmfs_server abort timed out; transaction may still be open");
            return false;
        },
        .lost_child, .dirty_group => {
            facts.aborts = 1;
            eb.logLine("eb-cvmfs: cvmfs_server abort result lost; transaction may still be open");
            return false;
        },
        .signaled => {
            facts.aborts = 1;
            eb.logLine("eb-cvmfs: signal during cvmfs_server abort; transaction may still be open");
            return false;
        },
        .start_err => |se| {
            const err_str = try eb.formatErrno(gpa, se.errno);
            defer gpa.free(err_str);
            eb.logPrint("eb-cvmfs: cannot start cvmfs_server abort: {s}", .{err_str});
            return false;
        },
    }
}

fn abortRecord(gpa: Allocator, repository: []const u8, facts: *Facts, env: ExecEnv, started: i128) !bool {
    if (!try runAbort(gpa, repository, facts, env)) return false;
    facts.transaction_duration_seconds = eb.roundMillisSeconds(eb.monotonicNs() - started);
    return true;
}

fn startError(gpa: Allocator, name: []const u8, e: linux.E) ![]u8 {
    const err_str = try eb.formatErrno(gpa, e);
    defer gpa.free(err_str);
    return std.fmt.allocPrint(gpa, "cannot start {s}: {s}", .{ name, err_str });
}

fn commandError(gpa: Allocator, name: []const u8, status: WaitStatus, stderr_bytes: []const u8) ![]u8 {
    const st_str = try status.formatDisplay(gpa);
    defer gpa.free(st_str);
    const trimmed = std.mem.trim(u8, stderr_bytes, " \t\r\n");
    if (trimmed.len == 0) {
        return std.fmt.allocPrint(gpa, "{s} failed with {s}", .{ name, st_str });
    }
    return std.fmt.allocPrint(gpa, "{s} failed with {s}: {s}", .{ name, st_str, trimmed });
}

fn commandStartExit(e: linux.E) u8 {
    return if (e == .NOENT) 127 else 126;
}

const VerifyParse = union(enum) {
    ok: VerifyCommand,
    err: []u8,
};

fn noShell(gpa: Allocator, command: []const u8) ![]u8 {
    const shown = try displayCommand(gpa, &.{command});
    defer gpa.free(shown);
    return std.fmt.allocPrint(gpa, "`--verify-cmd` {s} needs a shell, and eb-cvmfs runs none: give a program and its arguments, and put the logic in a program of its own", .{shown});
}

fn parseVerifyCommand(gpa: Allocator, command: []const u8) !VerifyParse {
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) {
        return .{ .err = try gpa.dupe(u8, "`--verify-cmd` must not be empty") };
    }
    if (requiresShell(command)) {
        return .{ .err = try noShell(gpa, command) };
    }
    const words = shellWordsSplit(gpa, command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingClosingQuote => {
            return .{ .err = try gpa.dupe(u8, "cannot parse `--verify-cmd`: missing closing quote") };
        },
    };
    if (words.len == 0) {
        gpa.free(words);
        return .{ .err = try gpa.dupe(u8, "`--verify-cmd` must not be empty") };
    }
    if (isAssignment(words[0]) or isShellWord(words[0])) {
        for (words) |w| gpa.free(w);
        gpa.free(words);
        return .{ .err = try noShell(gpa, command) };
    }
    return .{ .ok = .{ .words = words } };
}

/// POSIX shell word splitter matching Rust's `shell_words::split`.
fn shellWordsSplit(gpa: Allocator, input: []const u8) (Allocator.Error || error{MissingClosingQuote})![][]u8 {
    const State = enum { delimiter, unquoted, single_quoted, double_quoted, backslash, double_backslash };
    var state: State = .delimiter;
    var words: std.ArrayList([]u8) = .empty;
    errdefer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }
    var cur: std.ArrayList(u8) = .empty;
    errdefer cur.deinit(gpa);

    for (input) |c| {
        switch (state) {
            .delimiter => switch (c) {
                ' ', '\t', '\n' => {},
                '\'' => state = .single_quoted,
                '"' => state = .double_quoted,
                '\\' => state = .backslash,
                else => {
                    try cur.append(gpa, c);
                    state = .unquoted;
                },
            },
            .unquoted => switch (c) {
                ' ', '\t', '\n' => {
                    try words.append(gpa, try cur.toOwnedSlice(gpa));
                    state = .delimiter;
                },
                '\'' => state = .single_quoted,
                '"' => state = .double_quoted,
                '\\' => state = .backslash,
                else => try cur.append(gpa, c),
            },
            .backslash => {
                if (c != '\n') try cur.append(gpa, c);
                state = .unquoted;
            },
            .single_quoted => {
                if (c == '\'') {
                    state = .unquoted;
                } else {
                    try cur.append(gpa, c);
                }
            },
            .double_quoted => switch (c) {
                '"' => state = .unquoted,
                '\\' => state = .double_backslash,
                else => try cur.append(gpa, c),
            },
            .double_backslash => {
                switch (c) {
                    '\n' => {},
                    '$', '`', '"', '\\' => try cur.append(gpa, c),
                    else => {
                        try cur.append(gpa, '\\');
                        try cur.append(gpa, c);
                    },
                }
                state = .double_quoted;
            },
        }
    }

    switch (state) {
        .delimiter => {},
        .unquoted => try words.append(gpa, try cur.toOwnedSlice(gpa)),
        .backslash => {
            try cur.append(gpa, '\\');
            try words.append(gpa, try cur.toOwnedSlice(gpa));
        },
        .single_quoted, .double_quoted, .double_backslash => return error.MissingClosingQuote,
    }
    return words.toOwnedSlice(gpa);
}

fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    const name = word[0..eq];
    if (name.len == 0) return false;
    for (name, 0..) |b, idx| {
        const ok = b == '_' or std.ascii.isAlphabetic(b) or (idx > 0 and std.ascii.isDigit(b));
        if (!ok) return false;
    }
    return true;
}

fn isShellWord(word: []const u8) bool {
    const builtins = [_][]const u8{
        ".",        ":",        "alias",  "bg",     "break",   "case",  "cd",
        "command",  "continue", "do",     "done",   "elif",    "else",  "esac",
        "eval",     "exec",     "exit",   "export", "fc",      "fg",    "fi",
        "for",      "getopts",  "hash",   "if",     "in",      "jobs",  "read",
        "readonly", "return",   "set",    "shift",  "source",  "then",  "times",
        "trap",     "type",     "ulimit", "umask",  "unalias", "unset", "until",
        "wait",     "while",
    };
    for (builtins) |b| if (std.mem.eql(u8, word, b)) return true;
    return false;
}

fn requiresShell(command: []const u8) bool {
    const Quote = enum { unquoted, single, double };
    var quote: Quote = .unquoted;
    var escaped = false;
    var word_start = true;
    for (command) |c| {
        if (escaped) {
            escaped = false;
            word_start = false;
            continue;
        }
        switch (quote) {
            .single => if (c == '\'') {
                quote = .unquoted;
            },
            .double => switch (c) {
                '"' => quote = .unquoted,
                '\\' => escaped = true,
                '$', '`' => return true,
                else => {},
            },
            .unquoted => switch (c) {
                '\'' => {
                    quote = .single;
                    word_start = false;
                },
                '"' => {
                    quote = .double;
                    word_start = false;
                },
                '\\' => {
                    escaped = true;
                    word_start = false;
                },
                '|', '&', ';', '<', '>', '(', ')', '$', '`', '\n', '*', '?', '[' => return true,
                '~', '#', '!' => if (word_start) return true else {
                    word_start = false;
                },
                ' ', '\t', '\r', '\x0b', '\x0c' => word_start = true,
                else => word_start = false,
            },
        }
    }
    return false;
}

fn displayPublishCommand(gpa: Allocator, args: *const Args) ![]u8 {
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(gpa);
    try words.appendSlice(gpa, &.{ "cvmfs_server", "publish" });
    if (args.tag) |t| try words.appendSlice(gpa, &.{ "-a", t });
    if (args.tag_description) |d| try words.appendSlice(gpa, &.{ "-m", d });
    try words.append(gpa, args.repository);
    return displayCommand(gpa, words.items);
}

fn displayVerifyCommand(gpa: Allocator, command: VerifyCommand) ![]u8 {
    return displayCommand(gpa, command.words);
}

fn displayCommand(gpa: Allocator, words: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (words, 0..) |w, idx| {
        if (idx > 0) try out.append(gpa, ' ');
        const q = try shellWord(gpa, w);
        defer gpa.free(q);
        try out.appendSlice(gpa, q);
    }
    return out.toOwnedSlice(gpa);
}

fn shellWord(gpa: Allocator, word: []const u8) ![]u8 {
    var safe = word.len > 0;
    for (word) |b| {
        const ok = std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "_+-./:=,@%", b) != null;
        if (!ok) {
            safe = false;
            break;
        }
    }
    if (safe) return gpa.dupe(u8, word);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (word) |b| {
        if (b == '\'') {
            try out.appendSlice(gpa, "'\\''");
        } else {
            try out.append(gpa, b);
        }
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

test "shell display quotes only words that need it" {
    const gpa = std.testing.allocator;
    const s = try displayCommand(gpa, &.{ "sync", "--root=/cvmfs/repo", "two words", "it's" });
    defer gpa.free(s);
    try std.testing.expectEqualStrings("sync --root=/cvmfs/repo 'two words' 'it'\\''s'", s);
}

test "prometheus escapes repository label" {
    const gpa = std.testing.allocator;
    const facts: Facts = .{ .exit_code = 1, .aborts = 1 };
    const text = try prometheus(gpa, "repo\"with\\newline\n", &facts, null);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "repository=\"repo\\\"with\\\\newline\\n\"") != null);
}

test "verification runs a program and refuses shell syntax" {
    const gpa = std.testing.allocator;
    const direct = (try parseVerifyCommand(gpa, "check --path 'two words'")).ok;
    defer direct.deinit(gpa);
    const d_str = try displayVerifyCommand(gpa, direct);
    defer gpa.free(d_str);
    try std.testing.expectEqualStrings("check --path 'two words'", d_str);

    const shells = [_][]const u8{
        "test -s \"$CACHE\" && check",
        "command -v check",
        "A=1 check",
        "cat <<'EOF'\n'\nEOF",
    };
    for (shells) |shell| {
        const parsed = try parseVerifyCommand(gpa, shell);
        switch (parsed) {
            .ok => |v| {
                v.deinit(gpa);
                return error.TestUnexpectedResult;
            },
            .err => |msg| {
                defer gpa.free(msg);
                try std.testing.expect(std.mem.indexOf(u8, msg, "needs a shell, and eb-cvmfs runs none") != null);
            },
        }
    }
}

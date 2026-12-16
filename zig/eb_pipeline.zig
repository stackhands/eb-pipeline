//! Main `eb-pipeline` CLI binary (Zig port onto `zig_common`, Phase 4A).
//!
//! Includes native Zig execution subcommands (`__rebuild-dispatch`,
//! `__job-dir`, `__module-exec`, `__env0`, `__inventory-emit`) that replace
//! embedded `sh -c` / `bash -c` scripts and default `eb-where` subprocesses
//! with direct `zig_common` library calls (`lmod`, `inventory`, `fsprofile`,
//! `fsx`, `env`, `proc`, `sys`).

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const easystack = @import("easystack");

const schema = @import("schema.zig");
const templates = @import("templates.zig");
const site_mod = @import("site.zig");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");
const tools = @import("tools.zig");
const host = @import("host.zig");
const package_plan = @import("package_plan.zig");
const stack_checks = @import("stack_checks.zig");
const from_commit = @import("from_commit.zig");
const gap = @import("gap.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

const ROOT_HELP =
    \\Site-neutral EasyBuild pipeline driver configured by a per-site TOML file
    \\
    \\Usage: eb-pipeline <COMMAND>
    \\
    \\Commands:
    \\  check    Parse and validate a site file
    \\  schema   Print the site file reference: every key, type, default and meaning
    \\  init     Write a starter site file from a built-in template
    \\  explain  Print the resolved configuration of one or all targets
    \\  targets  Print the target names in file order, for a CI matrix or a shell loop
    \\  status   Print the last runs under the log root, newest first, from their summaries
    \\  metrics  Print Prometheus text, or a short JSON status, for one result file
    \\  plan     Compute phases, launch lines, environments and tool calls without executing
    \\  run      Execute the plan's phases as subprocesses
    \\  verify   Recompute the input record and check its inclusion proof
    \\  watch    Rebuild the recorded installs an EESSI change reaches, in dependency order
    \\  audit    Run eb-stack vulnerability checks and collect rebuild lists
    \\  closure  Publish or verify signed relocatable software closures via eb-local and eb-stack ledger
    \\  help     Print this message or the help of the given subcommand(s)
    \\
    \\Options:
    \\  -h, --help
    \\          Print help (see a summary with '-h')
    \\
    \\  -V, --version
    \\          Print version
    \\
    \\Examples:
    \\  eb-pipeline init --template small-cluster --out site.toml
    \\  eb-pipeline check --site site.toml
    \\  eb-pipeline check --list stack.yml --check-from-commit --easyconfigs-repo DIR
    \\  eb-pipeline check --site site.toml --gap-out DIR --generation NAME --shadow
    \\  eb-pipeline targets --site site.toml --format json
    \\  eb-pipeline plan --site site.toml --list list.txt --target cpu --build-type production --out plan.json
    \\  eb-pipeline run --site site.toml --list list.txt --target cpu --build-type production --result result.json
    \\  eb-pipeline watch --site site.toml --target cpu --build-type production --dry-run
    \\  eb-pipeline audit --site site.toml --target cpu --findings findings.csv --out-dir audit
    \\  eb-pipeline closure publish --site site.toml --out demo.tar.zst demo/1.0
    \\  eb-pipeline closure verify --site site.toml demo.tar.zst
    \\  eb-pipeline metrics --result result.json
    \\
    \\Companion commands from this package:
    \\  eb-retry-list
    \\  eb-shard-weights
    \\  eb-test-map
    \\  eb-junit
    \\  eb-cvmfs
    \\  eb-admin-report
    \\
    \\Configuration: most flags fall back to an EB_PIPELINE_<FLAG> variable
    \\(EB_PIPELINE_SITE, EB_PIPELINE_LIST, EB_PIPELINE_PACKAGE_PLAN,
    \\EB_PIPELINE_TARGET, EB_PIPELINE_BUILD_TYPE, EB_PIPELINE_RUN_ID,
    \\EB_PIPELINE_LOG_STAMP, EB_PIPELINE_LISTS_DIR, EB_PIPELINE_RESULT); a flag on
    \\the command line wins. Flags such as --out, --dry-run and --shard-plan have no
    \\variable; the environment reference lists which do.
    \\EB_PIPELINE__SECTION__KEY=value sets one site file value, for example
    \\EB_PIPELINE__FILESYSTEMS__SCRATCH=/scratch/eb; the result is validated like the
    \\file.
    \\
    \\Output streams: stdout carries plan, explain, schema, init, status, targets and
    \\metrics, and verify, and run --dry-run or watch --dry-run output only. Events go to stderr
    \\as `LEVEL [phase] target: message`. The result JSON goes to --result, a run's
    \\requested plan JSON to --plan-out, and each run's summary to summary.json and
    \\summary.html in its run directory,
    \\<log_root>/<log-stamp>/. Run --metrics-file atomically replaces a Prometheus
    \\text file when the run ends. `metrics` exits 0 when it can read the file,
    \\including when the run itself failed.
    \\
    \\Exit codes:
    \\   0  all requested work completed
    \\   1  work attempted and failed (a build line or a phase); see the result file
    \\   2  usage error, invalid site file, or a tool below its minimum version
    \\  75  a resource is temporarily unavailable or a step is pending; rerun
    \\  78  refused by a precondition, by admission or by eb-staged-rebuild; lines
    \\      built before the refusal stay built, see the result file
    \\ 130  interrupted by SIGINT, after the running child ended
    \\ 143  interrupted by SIGTERM, after the running child ended
    \\
    \\Sibling tool codes are mapped explicitly:
    \\  eb-stack stack admit
    \\                    0 admitted, 78 refused, 1 failed, 2 usage
    \\  eb-stack stack shard
    \\                    the code in shards.planner_exit_unsharded (default 3) means
    \\                    unsharded; the run continues
    \\  eb-staged-rebuild 2 is a refusal there; the driver records it as refused
    \\                    (exit 78), 75 as pending (exit 75), any other non-zero as failed
    \\  eb-keep-logs      rotate 75 means another rotate holds the log root's lock;
    \\                    the logs phase is recorded as skipped, any other non-zero
    \\                    as failed
    \\A signal (130, 143) or a usage error (2) ends the run with that code. Otherwise,
    \\when several apply: 1, then 78, then 75, then 0. Codes are never summed.
    \\
;

pub fn main(init: std.process.Init.Minimal) u8 {
    return runMain(init) catch |err| {
        eb.logPrint("ERROR [main] -: internal error: {s}", .{@errorName(err)});
        return eb.Exit.failed;
    };
}

fn runMain(init: std.process.Init.Minimal) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const all_args = try init.args.toSlice(a);
    const argv = try a.alloc([]const u8, all_args.len);
    for (argv, 0..) |*slot, i| slot.* = all_args[i];

    const envp: zc.proc.Envp = init.environ.block.slice.ptr;
    const env_map = zc.env.Env.fromEnvp(envp);

    if (argv.len < 2) {
        _ = zc.sys.writeAll(2, ROOT_HELP) catch {};
        return eb.Exit.usage;
    }

    const sub = argv[1];
    const rest = argv[2..];

    // Hidden native Zig execution helpers (replace embedded sh -c / bash -c / eb-where).
    if (std.mem.eql(u8, sub, "__rebuild-dispatch")) {
        return native_exec.runRebuildDispatch(a, rest, env_map, envp);
    }
    if (std.mem.eql(u8, sub, "__job-dir")) {
        return native_exec.runJobDir(a, rest, env_map, envp);
    }
    if (std.mem.eql(u8, sub, "__module-exec")) {
        return native_exec.runModuleExec(a, rest, env_map, envp);
    }
    if (std.mem.eql(u8, sub, "__env0")) {
        return native_exec.runEnv0(a, env_map);
    }
    if (std.mem.eql(u8, sub, "__inventory-emit")) {
        return native_exec.runInventoryEmit(a, rest);
    }

    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        if (try eb.writeStdoutChecked(a, ROOT_HELP)) |e| {
            return failWith(eb.Exit.failed, e);
        }
        return eb.Exit.ok;
    }
    if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-V")) {
        const line = try std.fmt.allocPrint(a, "eb-pipeline {s}\n", .{build_options.version});
        if (try eb.writeStdoutChecked(a, line)) |e| {
            return failWith(eb.Exit.failed, e);
        }
        return eb.Exit.ok;
    }

    if (std.mem.eql(u8, sub, "schema")) return cmdSchema(a, rest);
    if (std.mem.eql(u8, sub, "init")) return cmdInit(a, rest, env_map);
    if (std.mem.eql(u8, sub, "targets")) return cmdTargets(a, rest, env_map);
    if (std.mem.eql(u8, sub, "explain")) return cmdExplain(a, rest, env_map);
    if (std.mem.eql(u8, sub, "check")) return cmdCheck(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "plan")) return cmdPlan(a, rest, env_map);

    eb.logPrint("error: unrecognized subcommand '{s}'", .{sub});
    return eb.Exit.usage;
}

// ---------- CLI Parsing Helpers ----------

fn failUsage(msg: []const u8) u8 {
    eb.logPrint("ERROR [main] -: {s}", .{msg});
    return eb.Exit.usage;
}

fn failWith(code: u8, msg: []const u8) u8 {
    eb.logPrint("ERROR [main] -: {s}", .{msg});
    return code;
}

fn takeFlagVal(args: []const []const u8, idx: *usize, name: []const u8) ?[]const u8 {
    const arg = args[idx.*];
    if (std.mem.eql(u8, arg, name)) {
        if (idx.* + 1 < args.len) {
            idx.* += 1;
            return args[idx.*];
        }
        return null;
    }
    if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    return null;
}

fn matchFlagName(arg: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, arg, name)) return true;
    return std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=';
}

fn validateOptionValue(opt_name: []const u8, value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    if (std.mem.trim(u8, v, " \t\r\n").len == 0) return opt_name;
    for (v) |c| {
        if (std.ascii.isControl(c)) return opt_name;
    }
    return null;
}

fn isBoolishTrue(raw: []const u8) ?bool {
    const v = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(v, "1") or std.ascii.eqlIgnoreCase(v, "true") or
        std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "y") or
        std.ascii.eqlIgnoreCase(v, "on")) return true;
    if (std.ascii.eqlIgnoreCase(v, "0") or std.ascii.eqlIgnoreCase(v, "false") or
        std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "n") or
        std.ascii.eqlIgnoreCase(v, "off")) return false;
    return null;
}

fn siteFileCanonical(a: Allocator, path: []const u8) !?[]u8 {
    var buf: [zc.sys.path_max]u8 = undefined;
    if (zc.fsx.realpath(zc.fsx.cwd, path, &buf)) |rp| {
        return try a.dupe(u8, rp);
    } else |_| {}
    if (path.len > 0 and path[0] == '/') return try a.dupe(u8, path);
    if (zc.fsx.realpath(zc.fsx.cwd, ".", &buf)) |cwd| {
        return try std.fs.path.join(a, &.{ cwd, path });
    } else |_| {}
    return null;
}

fn physicalLogRoot(a: Allocator, s: *schema.Site) !void {
    const written = s.filesystems.log_root;
    var buf: [zc.sys.path_max]u8 = undefined;
    const physical = zc.fsx.realpath(zc.fsx.cwd, written, &buf) catch return;
    if (!std.mem.eql(u8, physical, std.mem.trimEnd(u8, written, "/"))) {
        eb.logPrint("INFO [site] {s}: filesystems.log_root {s} is {s} on this host", .{ s.site.name, written, physical });
        s.filesystems.log_root = try a.dupe(u8, physical);
    }
}

fn loadValidSite(a: Allocator, path: []const u8, lists_dir: ?[]const u8, env_map: zc.env.Env) !union(enum) {
    ok: schema.Site,
    err: struct { code: u8, msg: []const u8 },
} {
    const s = switch (try site_mod.load(a, path, env_map)) {
        .ok => |st| st,
        .err => |m| return .{ .err = .{ .code = eb.Exit.usage, .msg = m } },
    };
    const errs = try site_mod.validate(a, &s, lists_dir);
    if (errs.len > 0) {
        for (errs) |e| eb.logPrint("ERROR [check] {s}: {s}", .{ s.site.name, e });
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "{d} problem(s) in the site file", .{errs.len}),
        } };
    }
    return .{ .ok = s };
}

fn writeTextOrFile(a: Allocator, text: []const u8, out_path: ?[]const u8) !?[]const u8 {
    if (out_path) |p| {
        if (!std.mem.eql(u8, p, "-")) {
            if (try eb.writeAtomic(a, p, text)) |e| {
                return try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ p, e });
            }
            return null;
        }
    }
    if (try eb.writeStdoutChecked(a, text)) |e| return e;
    return null;
}

// ---------- Subcommand: schema ----------

fn cmdSchema(a: Allocator, args: []const []const u8) !u8 {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline schema\n\nPrint the site file reference: every key, type, default and meaning.\n");
            return eb.Exit.ok;
        }
        return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
    }
    const text = try schema.reference(a);
    if (try eb.writeStdoutChecked(a, text)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: init ----------

fn cmdInit(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var template_name: ?[]const u8 = null;
    var list_flag = false;
    var out_path: ?[]const u8 = null;
    var hints: ?bool = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline init [--template NAME | --list] [--out FILE] [--hints]\n");
            return eb.Exit.ok;
        } else if (std.mem.eql(u8, arg, "--list")) {
            list_flag = true;
        } else if (std.mem.eql(u8, arg, "--hints")) {
            hints = true;
        } else if (std.mem.startsWith(u8, arg, "--hints=")) {
            const b = isBoolishTrue(arg["--hints=".len..]) orelse
                return failUsage(try std.fmt.allocPrint(a, "invalid value for --hints: `{s}`", .{arg["--hints=".len..]}));
            hints = b;
        } else if (matchFlagName(arg, "--template")) {
            template_name = takeFlagVal(args, &i, "--template") orelse return failUsage("--template requires a value");
        } else if (matchFlagName(arg, "--out")) {
            out_path = takeFlagVal(args, &i, "--out") orelse return failUsage("--out requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (hints == null) {
        if (env_map.get("EB_PIPELINE_INIT_HINTS")) |raw| {
            if (raw.len > 0) {
                hints = isBoolishTrue(raw) orelse
                    return failUsage(try std.fmt.allocPrint(a, "invalid value for EB_PIPELINE_INIT_HINTS: `{s}`", .{raw}));
            }
        }
    }
    const want_hints = hints orelse false;

    if (list_flag) {
        var buf: std.ArrayList(u8) = .empty;
        for (templates.templates) |t| {
            try buf.print(a, "{s:<16} {s}\n", .{ t.name, t.summary });
        }
        if (try eb.writeStdoutChecked(a, buf.items)) |e| return failWith(eb.Exit.failed, e);
        return eb.Exit.ok;
    }

    const name = template_name orelse return failUsage("the following required arguments were not provided:\n  --template <TEMPLATE>");
    const tmpl = templates.get(name) orelse {
        var known: std.ArrayList(u8) = .empty;
        for (templates.templates, 0..) |t, idx| {
            if (idx > 0) try known.appendSlice(a, ", ");
            try known.appendSlice(a, t.name);
        }
        return failUsage(try std.fmt.allocPrint(a, "unknown template `{s}`; known: {s}", .{ name, known.items }));
    };

    var wrote_path: ?[]const u8 = null;
    if (out_path == null or std.mem.eql(u8, out_path.?, "-")) {
        if (try eb.writeStdoutChecked(a, tmpl.text)) |e| return failWith(eb.Exit.failed, e);
    } else {
        const p = out_path.?;
        const fd = zc.sys.openat(zc.fsx.cwd, p, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o666) catch |err| {
            const detail = try eb.formatOsError(a, err);
            const code: u8 = if (err == error.Exists) eb.Exit.usage else eb.Exit.failed;
            return failWith(code, try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ p, detail }));
        };
        const write_res = zc.sys.writeAll(fd, tmpl.text);
        const sync_res = if (write_res) |_| zc.sys.fsync(fd) else |_| {};
        zc.sys.close(fd);
        if (write_res) |_| {
            if (sync_res) |_| {} else |err| {
                zc.sys.unlinkat(zc.fsx.cwd, p, 0) catch {};
                return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ p, try eb.formatOsError(a, err) }));
            }
        } else |err| {
            zc.sys.unlinkat(zc.fsx.cwd, p, 0) catch {};
            return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ p, try eb.formatOsError(a, err) }));
        }
        const msg = try std.fmt.allocPrint(a, "INFO [init] -: wrote template {s} to {s}\n", .{ tmpl.name, p });
        zc.sys.writeAll(2, msg) catch |err| return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot write stderr: {s}", .{@errorName(err)}));
        wrote_path = p;
    }

    if (want_hints) {
        if (wrote_path) |p| {
            const h1 = try std.fmt.allocPrint(a, "INFO [init] hint: check the site file with `eb-pipeline check --site {s}`\n", .{p});
            zc.sys.writeAll(2, h1) catch {};
            if (std.mem.eql(u8, tmpl.name, "eessi-site") or std.mem.eql(u8, tmpl.name, "small-cluster")) {
                const h2 = try std.fmt.allocPrint(a, "INFO [init] hint: list target names with `eb-pipeline targets --site {s}`\n", .{p});
                zc.sys.writeAll(2, h2) catch {};
                zc.sys.writeAll(2, "INFO [init] hint: see docs/orgmode/howto/install.org to install from source\n") catch {};
            }
        } else {
            zc.sys.writeAll(2, "INFO [init] hint: write the template with --out site.toml to print next steps\n") catch {};
        }
    }
    return eb.Exit.ok;
}

// ---------- Subcommand: targets ----------

fn cmdTargets(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var fmt: enum { text, json } = .text;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline targets --site FILE [--format text|json]\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--format")) {
            const fv = takeFlagVal(args, &i, "--format") orelse return failUsage("--format requires a value");
            if (std.mem.eql(u8, fv, "text")) fmt = .text else if (std.mem.eql(u8, fv, "json")) fmt = .json else return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --format", .{fv}));
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };

    var out: std.ArrayList(u8) = .empty;
    switch (fmt) {
        .text => {
            for (s.targets) |t| {
                try out.appendSlice(a, t.name);
                try out.append(a, '\n');
            }
        },
        .json => {
            try out.append(a, '[');
            for (s.targets, 0..) |t, idx| {
                if (idx > 0) try out.append(a, ',');
                try eb.writeJsonString(&out, a, t.name);
            }
            try out.appendSlice(a, "]\n");
        },
    }
    if (try eb.writeStdoutChecked(a, out.items)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: explain ----------

fn cmdExplain(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var target: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var fmt: enum { toml, json } = .toml;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline explain --site FILE [--target NAME] [--build-type NAME] [--format toml|json]\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--target")) {
            target = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--build-type")) {
            build_type = takeFlagVal(args, &i, "--build-type") orelse return failUsage("--build-type requires a value");
        } else if (matchFlagName(arg, "--format")) {
            const fv = takeFlagVal(args, &i, "--format") orelse return failUsage("--format requires a value");
            if (std.mem.eql(u8, fv, "toml")) fmt = .toml else if (std.mem.eql(u8, fv, "json")) fmt = .json else return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --format", .{fv}));
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (validateOptionValue("--build-type", build_type)) |opt| {
        return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    }
    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const sf = try siteFileCanonical(a, sp);
    const res = switch (fmt) {
        .json => try resolve.explainJson(a, &s, sf, target, build_type, "eb-pipeline"),
        .toml => try resolve.explainToml(a, &s, sf, target, build_type, "eb-pipeline"),
    };
    switch (res) {
        .ok => |text| {
            if (try eb.writeStdoutChecked(a, text)) |e| return failWith(eb.Exit.failed, e);
            return eb.Exit.ok;
        },
        .err => |msg| return failUsage(msg),
    }
}

// ---------- Subcommand: check ----------

fn cmdCheck(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var lists_dir: ?[]const u8 = env_map.get("EB_PIPELINE_LISTS_DIR");
    var probe_tools = false;
    var list_path: ?[]const u8 = env_map.get("EB_PIPELINE_LIST");
    var target: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var target_from_cli = false;
    var checks: std.ArrayList(stack_checks.StackCheck) = .empty;
    var check_from_commit = false;
    var fc_opts: from_commit.Options = .{};
    var gap_args: gap.GapArgs = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline check --site FILE [--lists-dir DIR] [--probe-tools] [--list FILE] [--target NAME] [--stack-checks CHECKS] [--check-from-commit] [--gap-out DIR --generation NAME [--shadow]]\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--lists-dir")) {
            lists_dir = takeFlagVal(args, &i, "--lists-dir") orelse return failUsage("--lists-dir requires a value");
        } else if (std.mem.eql(u8, arg, "--probe-tools")) {
            probe_tools = true;
        } else if (matchFlagName(arg, "--list")) {
            list_path = takeFlagVal(args, &i, "--list") orelse return failUsage("--list requires a value");
        } else if (matchFlagName(arg, "--target")) {
            target = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
            target_from_cli = true;
        } else if (matchFlagName(arg, "--stack-checks")) {
            const raw = takeFlagVal(args, &i, "--stack-checks") orelse return failUsage("--stack-checks requires a value");
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |tok| {
                const c = stack_checks.StackCheck.fromStr(tok) orelse
                    return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --stack-checks", .{tok}));
                try checks.append(a, c);
            }
        } else if (std.mem.eql(u8, arg, "--check-from-commit")) {
            check_from_commit = true;
        } else if (matchFlagName(arg, "--easyconfigs-repo")) {
            fc_opts.easyconfigs_repo = takeFlagVal(args, &i, "--easyconfigs-repo") orelse return failUsage("--easyconfigs-repo requires a value");
        } else if (matchFlagName(arg, "--easyblocks-repo")) {
            fc_opts.easyblocks_repo = takeFlagVal(args, &i, "--easyblocks-repo") orelse return failUsage("--easyblocks-repo requires a value");
        } else if (matchFlagName(arg, "--easybuild-version")) {
            fc_opts.easybuild_version = takeFlagVal(args, &i, "--easybuild-version") orelse return failUsage("--easybuild-version requires a value");
        } else if (matchFlagName(arg, "--gap-out")) {
            gap_args.gap_out = takeFlagVal(args, &i, "--gap-out") orelse return failUsage("--gap-out requires a value");
        } else if (matchFlagName(arg, "--generation")) {
            gap_args.generation = takeFlagVal(args, &i, "--generation") orelse return failUsage("--generation requires a value");
        } else if (std.mem.eql(u8, arg, "--shadow")) {
            gap_args.shadow = true;
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (target_from_cli and checks.items.len == 0) {
        return failUsage("'--target' requires '--stack-checks <CHECKS>'");
    }

    if ((fc_opts.easyconfigs_repo != null or fc_opts.easyblocks_repo != null or fc_opts.easybuild_version != null) and !check_from_commit) {
        return failUsage("--easyconfigs-repo, --easyblocks-repo, and --easybuild-version require --check-from-commit");
    }
    if (check_from_commit and list_path == null) return failUsage("--check-from-commit requires --list");
    if (checks.items.len > 0 and list_path == null) return failUsage("--stack-checks requires --list");
    if (gap_args.gap_out != null and gap_args.generation == null) return failUsage("--gap-out requires --generation");
    if (gap_args.generation != null and gap_args.gap_out == null) return failUsage("--generation requires --gap-out");
    if (gap_args.shadow and gap_args.gap_out == null) return failUsage("--shadow requires --gap-out");

    if (validateOptionValue("--generation", gap_args.generation)) |opt| {
        return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    }
    if (check_from_commit) {
        if (validateOptionValue("--easybuild-version", fc_opts.easybuild_version)) |opt| {
            return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
        }
    }

    var loaded_site: ?schema.Site = null;
    if (site_path) |sp| {
        switch (try loadValidSite(a, sp, lists_dir, env_map)) {
            .ok => |st| loaded_site = st,
            .err => |e| return failWith(e.code, e.msg),
        }
    } else if (!check_from_commit or checks.items.len > 0) {
        return failUsage("pass --site or --check-from-commit with --list");
    }

    var code: u8 = eb.Exit.ok;
    if (loaded_site) |*s| {
        if (s.modules.init.len > 0 and s.modules.unuse_path and !std.mem.startsWith(u8, s.modules.init[0], "/")) {
            eb.logPrint(
                "WARN [check] {s}: modules.unuse_path clears MODULEPATH after shell_init, so `{s}` has no path to load from; load it by absolute path or drop unuse_path",
                .{ s.site.name, s.modules.init[0] },
            );
        }
        if (s.admissionOn()) |adm| {
            if (adm.required and (adm.quota_cmd == null or adm.reservations == null)) {
                eb.logPrint("WARN [check] {s}: admission.required is set without quota_cmd and reservations; `run` will refuse with exit 78", .{s.site.name});
            }
            if (adm.live_jobs_cmd == null and adm.quota_cmd != null and adm.reservations != null) {
                eb.logPrint("WARN [check] {s}: admission.live_jobs_cmd is unset; stack admit then counts every other job's reservation, including those of jobs that ended without removing theirs", .{s.site.name});
            }
        }
        if (probe_tools) {
            const probs = try host.localProblems(a, s, env_map);
            for (probs) |p| eb.logPrint("WARN [check] {s}: {s}", .{ s.site.name, p });
            if (try host.ebProblem(a, s, env_map, envp)) |p| eb.logPrint("WARN [check] {s}: {s}", .{ s.site.name, p });
            if (try tools.checkVersions(a, s, true, env_map, envp)) |prob| {
                return failUsage(prob);
            }
        }
        if (checks.items.len > 0) {
            if (try stack_checks.run(a, s, list_path.?, target, checks.items, env_map, envp)) |err| {
                return failWith(err.code, err.msg);
            }
        }
        if (try gap.run(a, s, gap_args, env_map, envp)) |err| {
            return failWith(err.code, err.msg);
        }
        eb.logPrint("INFO [check] {s}: site file is valid", .{s.site.name});
    }

    if (check_from_commit) {
        const s_ptr: ?*const schema.Site = if (loaded_site) |*s| s else null;
        switch (try from_commit.run(a, s_ptr, list_path.?, fc_opts, env_map, envp)) {
            .ok => |fc| if (fc != 0) {
                code = fc;
            },
            .err => |e| return failWith(e.code, e.msg),
        }
    }
    return code;
}

// ---------- Subcommand: plan ----------

fn cmdPlan(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var list_path: ?[]const u8 = env_map.get("EB_PIPELINE_LIST");
    var pkg_plan_path: ?[]const u8 = env_map.get("EB_PIPELINE_PACKAGE_PLAN");
    var list_from_cli = false;
    var pkg_from_cli = false;
    var verify_pkg_plan = false;
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var run_id: ?[]const u8 = env_map.get("EB_PIPELINE_RUN_ID");
    var log_stamp: ?[]const u8 = env_map.get("EB_PIPELINE_LOG_STAMP");
    var offline_bundle: ?[]const u8 = null;
    var require_offline = false;
    var out_path: ?[]const u8 = null;
    var shard_plan: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline plan --site FILE (--list FILE | --package-plan DIR) --target NAME --build-type NAME [--run-id ID] [--log-stamp STAMP] [--out FILE] [--shard-plan DIR] [--offline-bundle DIR] [--require-offline] [--verify-package-plan]\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--list")) {
            list_path = takeFlagVal(args, &i, "--list") orelse return failUsage("--list requires a value");
            list_from_cli = true;
        } else if (matchFlagName(arg, "--package-plan")) {
            pkg_plan_path = takeFlagVal(args, &i, "--package-plan") orelse return failUsage("--package-plan requires a value");
            pkg_from_cli = true;
        } else if (std.mem.eql(u8, arg, "--verify-package-plan")) {
            verify_pkg_plan = true;
        } else if (matchFlagName(arg, "--target")) {
            target_name = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--build-type")) {
            build_type = takeFlagVal(args, &i, "--build-type") orelse return failUsage("--build-type requires a value");
        } else if (matchFlagName(arg, "--run-id")) {
            run_id = takeFlagVal(args, &i, "--run-id") orelse return failUsage("--run-id requires a value");
        } else if (matchFlagName(arg, "--log-stamp")) {
            log_stamp = takeFlagVal(args, &i, "--log-stamp") orelse return failUsage("--log-stamp requires a value");
        } else if (matchFlagName(arg, "--offline-bundle")) {
            offline_bundle = takeFlagVal(args, &i, "--offline-bundle") orelse return failUsage("--offline-bundle requires a value");
        } else if (std.mem.eql(u8, arg, "--require-offline")) {
            require_offline = true;
        } else if (matchFlagName(arg, "--out")) {
            out_path = takeFlagVal(args, &i, "--out") orelse return failUsage("--out requires a value");
        } else if (matchFlagName(arg, "--shard-plan")) {
            shard_plan = takeFlagVal(args, &i, "--shard-plan") orelse return failUsage("--shard-plan requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    // Resolve --list vs --package-plan conflict (CLI flag overrides env var of the other).
    if (list_from_cli and pkg_from_cli) {
        return failUsage("--list cannot be used with --package-plan");
    }
    if (list_from_cli) pkg_plan_path = null;
    if (pkg_from_cli) list_path = null;
    if (list_path != null and pkg_plan_path != null) {
        return failUsage("--list cannot be used with --package-plan");
    }
    if (list_path == null and pkg_plan_path == null) {
        return failUsage("the following required arguments were not provided:\n  --list <LIST> | --package-plan <PACKAGE_PLAN>");
    }
    if (verify_pkg_plan and pkg_plan_path == null) return failUsage("--verify-package-plan requires --package-plan");
    if (require_offline and offline_bundle == null) return failUsage("--require-offline requires --offline-bundle");

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    const bt = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");

    if (validateOptionValue("--build-type", bt)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    if (validateOptionValue("--run-id", run_id)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));

    if (list_path) |lp| {
        if (!std.unicode.utf8ValidateSlice(lp)) {
            return failUsage("--list path is not valid UTF-8 and cannot be represented in JSON");
        }
    }
    if (pkg_plan_path) |pp| {
        if (!std.unicode.utf8ValidateSlice(pp)) {
            return failUsage("--package-plan path is not valid UTF-8 and cannot be represented in JSON");
        }
    }

    const inputs = [_]eb.NamedInput{
        .{ .option = "--site", .path = sp },
        .{ .option = "--list", .path = list_path },
    };
    if (try eb.refuseOutputAlias(a, "--out", out_path, &inputs)) |alias_err| {
        return failUsage(alias_err);
    }

    if (log_stamp) |st| {
        if (!eb.isLogStamp(st)) {
            return failUsage(try std.fmt.allocPrint(a, "--log-stamp `{s}` is not a UTC time as YYYYMMDD_HHMMSS", .{st}));
        }
    }

    var s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    try physicalLogRoot(a, &s);

    const target = switch (try s.targetOrErr(a, tn)) {
        .ok => |t| t,
        .err => |msg| return failUsage(msg),
    };

    const sources = s.sourcesOn();
    if (offline_bundle != null) {
        const conf = sources orelse return failUsage("--offline-bundle needs an enabled [sources] table with prefetch = true");
        const ecs = if (conf.easyconfigs.len > 0) conf.easyconfigs else (if (s.shards) |sh| sh.easyconfigs else &.{});
        if (ecs.len == 0) return failUsage("--offline-bundle needs sources.easyconfigs or shards.easyconfigs");
        if (s.filesystems.source_paths.len == 0) return failUsage("--offline-bundle needs filesystems.source_paths");
        if (require_offline and conf.offline_wrapper.len == 0) return failUsage("--require-offline needs sources.offline_wrapper");
    }

    var pkg_input: ?package_plan.Input = null;
    var input_name: []const u8 = "";
    var lines: []const list_mod.ListLine = &.{};

    if (pkg_plan_path) |pp| {
        switch (try package_plan.load(a, pp)) {
            .ok => |inp| {
                pkg_input = inp;
                input_name = inp.bundle;
                lines = inp.lines;
            },
            .err => |msg| return failUsage(msg),
        }
    } else {
        const lp = list_path.?;
        if (easystack.isEasystack(lp)) {
            switch (try easystack.read(a, lp)) {
                .ok => |ls| lines = ls,
                .err => |msg| return failUsage(msg),
            }
        } else {
            const text = eb.readTextFile(a, lp, 32 * 1024 * 1024) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return failUsage(try std.fmt.allocPrint(a, "cannot read list {s}: {s}", .{ lp, detail }));
            };
            switch (try list_mod.parseList(a, text)) {
                .ok => |ls| lines = ls,
                .err => |msg| return failUsage(msg),
            }
        }
        input_name = lp;
    }

    if (lines.len == 0) {
        return failUsage(try std.fmt.allocPrint(a, "input {s} holds no lines", .{input_name}));
    }

    const eff_stamp = log_stamp orelse "<log-stamp>";
    const eff_run_id = run_id orelse "<run-id>";

    var planner: plan_mod.Planner = .{
        .scope = .{
            .site = &s,
            .site_file = try siteFileCanonical(a, sp),
            .target = target,
            .build_type = bt,
            .run_id = eff_run_id,
            .log_stamp = eff_stamp,
            .self_bin = "eb-pipeline",
        },
        .list_path = input_name,
        .offline_bundle = offline_bundle,
        .offline_wrapper = if (require_offline) sources.?.offline_wrapper else &.{},
        .package_plan_input = pkg_input,
        .verify_package_plan = verify_pkg_plan,
    };

    const units: ?[]const plan_mod.Unit = if (shard_plan) |spd| switch (try plan_mod.readUnits(a, spd)) {
        .ok => |u| u,
        .err => |f| return failWith(f.code, f.msg),
    } else null;

    const plan = switch (try plan_mod.buildPlan(a, &planner, lines, units)) {
        .ok => |pl| pl,
        .err => |f| return failWith(f.code, f.msg),
    };

    const json = try plan_mod.planToJson(a, &plan);
    if (try writeTextOrFile(a, json, out_path)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

test "import all Phase 4A modules for unit test discovery" {
    _ = schema;
    _ = templates;
    _ = site_mod;
    _ = resolve;
    _ = plan_mod;
    _ = tools;
    _ = host;
    _ = package_plan;
    _ = stack_checks;
    _ = from_commit;
    _ = gap;
    _ = native_exec;
    _ = @import("lint.zig");
    _ = @import("select.zig");
    _ = @import("eessi.zig");
}

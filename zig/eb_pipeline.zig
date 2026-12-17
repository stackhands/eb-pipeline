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
const metrics_mod = @import("metrics.zig");
const notify_mod = @import("notify.zig");
const sbom_mod = @import("sbom.zig");
const staging_mod = @import("staging.zig");
const resume_mod = @import("resume.zig");
const offline_mod = @import("offline.zig");
const batch_mod = @import("batch.zig");
const summary_mod = @import("summary.zig");
const attest_mod = @import("attest.zig");
const audit_mod = @import("audit.zig");
const closure_mod = @import("closure.zig");
const completions_mod = @import("completions.zig");
const run_mod = @import("run.zig");
const watch_mod = @import("watch.zig");
const eessi_mod = @import("eessi.zig");

const Allocator = std.mem.Allocator;

const WATCH_HELP =
    \\Rebuild the recorded installs an EESSI change reaches, in dependency order
    \\
    \\Usage: eb-pipeline watch [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE>
    \\
    \\Options:
    \\      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]
    \\      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]
    \\      --build-type <BUILD_TYPE>  Build type of the rebuild (selects per-build-type overrides) [env: EB_PIPELINE_BUILD_TYPE=]
    \\      --run-id <RUN_ID>          Run label of the rebuild. Default: the log stamp [env: EB_PIPELINE_RUN_ID=]
    \\      --log-stamp <LOG_STAMP>    Timestamp directory of the rebuild under the log root, as for `run`. Default: the current UTC time [env: EB_PIPELINE_LOG_STAMP=]
    \\      --dry-run                  Print the plan and rebuild nothing
    \\      --adopt                    Record every install in the target's module tree against the EESSI loaded now, in place of the record, and rebuild nothing
    \\      --plan-out <PLAN_OUT>      Write the plan JSON here
    \\      --result <RESULT>          Write the rebuild's result JSON here
    \\  -h, --help                     Print help
    \\
    \\Exit codes of watch:
    \\  0    nothing to rebuild: no install is recorded, EESSI is as recorded, or no
    \\       recorded install needs a rebuild; --dry-run printed the plan; --adopt
    \\       recorded the installs; or the rebuild succeeded
    \\  1    the rebuild failed, an eb-stack call failed, or the record, state
    \\       file, plan or rebuild list could not be read or written
    \\  2    invalid arguments or site file, or eb-stack below its min_version
    \\  75   another watch of the target holds its lock, the module environment did
    \\       not load, the EESSI repository or a module tree cannot be read, or the
    \\       repository holds a newer generation directory than the loaded EESSI
    \\       version (watch only detects that; --adopt skips the check)
    \\  78   [watch] is off, the module environment loads no EESSI, recorded installs
    \\       were built against another EESSI version or CPU subdirectory, eb-stack is
    \\       missing, or no easyconfig tree has the easyconfig of a vanished module
    \\  130  SIGINT
    \\  143  SIGTERM
    \\The rebuild's exit code is watch's, so its phases' 75 and 78 pass through.
    \\
;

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

    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        if (try eb.writeStdoutChecked(a, ROOT_HELP)) |e| {
            return failWith(eb.Exit.failed, e);
        }
        return eb.Exit.ok;
    }
    if (std.mem.eql(u8, sub, "help")) {
        if (rest.len == 0) {
            if (try eb.writeStdoutChecked(a, ROOT_HELP)) |e| {
                return failWith(eb.Exit.failed, e);
            }
            return eb.Exit.ok;
        }
        const help_flag = [_][]const u8{"--help"};
        return dispatchSubcommand(a, rest[0], &help_flag, env_map, envp);
    }
    if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-V")) {
        const line = try std.fmt.allocPrint(a, "eb-pipeline {s}\n", .{build_options.version});
        if (try eb.writeStdoutChecked(a, line)) |e| {
            return failWith(eb.Exit.failed, e);
        }
        return eb.Exit.ok;
    }

    return dispatchSubcommand(a, sub, rest, env_map, envp);
}

fn dispatchSubcommand(
    a: Allocator,
    sub: []const u8,
    rest: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !u8 {
    if (std.mem.eql(u8, sub, "schema")) return cmdSchema(a, rest);
    if (std.mem.eql(u8, sub, "init")) return cmdInit(a, rest, env_map);
    if (std.mem.eql(u8, sub, "targets")) return cmdTargets(a, rest, env_map);
    if (std.mem.eql(u8, sub, "explain")) return cmdExplain(a, rest, env_map);
    if (std.mem.eql(u8, sub, "check")) return cmdCheck(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "plan")) return cmdPlan(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "run")) return cmdRun(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "verify")) return cmdVerify(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "watch")) return cmdWatch(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "audit")) return cmdAudit(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "closure")) return cmdClosure(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "status")) return cmdStatus(a, rest, env_map);
    if (std.mem.eql(u8, sub, "metrics")) return cmdMetrics(a, rest, env_map);
    if (std.mem.eql(u8, sub, "completions")) return cmdCompletions(a, rest);
    if (std.mem.eql(u8, sub, "man")) return cmdMan(a, rest);
    if (std.mem.eql(u8, sub, "run-batch")) return cmdRunBatch(a, rest, env_map);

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
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline init [OPTIONS]\n\nOptions:\n      --template <NAME>  Built-in template name\n      --list             List built-in templates\n      --out <FILE>       Output file path\n      --hints            Include inline field comments\n  -h, --help             Print help\n");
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
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline targets [OPTIONS] --site <SITE>\n\nOptions:\n      --site <SITE>      Site file [env: EB_PIPELINE_SITE=]\n      --format <FORMAT>  Output format: text or json [default: text]\n  -h, --help             Print help\n");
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
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline explain [OPTIONS] --site <SITE>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --target <TARGET>          Target name\n      --build-type <BUILD_TYPE>  Build type\n      --format <FORMAT>          Output format: toml or json [default: toml]\n  -h, --help                     Print help\n");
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
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline check [OPTIONS]\n\nOptions:\n      --site <SITE>                  Site file [env: EB_PIPELINE_SITE=]\n      --lists-dir <LISTS_DIR>        Directory that must hold every build list a target names\n      --list <LIST>                  Build list or easystack to pass to requested eb-stack checks\n      --target <TARGET>              Limit target-dependent settings to this target\n      --probe-tools                  Check configured helper tool versions\n      --stack-checks <CHECKS>        Comma-separated eb-stack checks\n      --check-from-commit            Verify --from-commit pins via eb-stack\n      --gap-out <DIR>                Write gap analysis report directory\n      --generation <NAME>            Target generation for gap analysis\n      --shadow                       Run shadow gap check\n  -h, --help                         Print help\n");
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

fn cmdPlan(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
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
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline plan [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --list <LIST>              Build list or easystack [env: EB_PIPELINE_LIST=]\n      --package-plan <DIR>       Package plan directory\n      --verify-package-plan      Verify package plan checksums\n      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]\n      --build-type <BUILD_TYPE>  Build type [env: EB_PIPELINE_BUILD_TYPE=]\n      --run-id <RUN_ID>          Run identifier [env: EB_PIPELINE_RUN_ID=]\n      --log-stamp <LOG_STAMP>    Log directory stamp [env: EB_PIPELINE_LOG_STAMP=]\n      --out <OUT>                Write plan JSON to FILE\n      --shard-plan <DIR>         Precomputed shard plan directory\n      --offline-bundle <DIR>     Offline bundle directory\n      --require-offline          Refuse to run without an offline bundle\n  -h, --help                     Print help\n");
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

    var plan = switch (try plan_mod.buildPlan(a, &planner, lines, units)) {
        .ok => |pl| pl,
        .err => |f| return failWith(f.code, f.msg),
    };

    if (s.attestOn()) |conf| {
        const lp = list_path orelse return failUsage("attest needs --list");
        const att_req: attest_mod.Request = .{
            .site = &s,
            .attest = conf,
            .site_path = sp,
            .list_path = lp,
            .lines = lines,
            .target = tn,
        };
        const att = switch (try attest_mod.append(a, &att_req, env_map, envp)) {
            .ok => |v| v,
            .err => |f| return failWith(f.code, f.msg),
        };
        var att_buf: std.ArrayList(u8) = .empty;
        try attest_mod.writeAttestationJson(&att_buf, a, &att, 0);
        plan.input_attestation_json = try att_buf.toOwnedSlice(a);
    }

    const json = try plan_mod.planToJson(a, &plan);
    if (try writeTextOrFile(a, json, out_path)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: status ----------

fn cmdStatus(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var target: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var last: u16 = 10;
    var problems_only = false;
    var json_fmt = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline status [OPTIONS] --site <SITE>\n\nOptions:\n      --site <SITE>      Site file [env: EB_PIPELINE_SITE=]\n      --target <TARGET>  Limit to one target [env: EB_PIPELINE_TARGET=]\n      --last <N>         Show the last N runs [default: 10]\n      --problems-only    Only show runs that were not clean\n      --format <FORMAT>  Output format: text or json [default: text]\n  -h, --help             Print help\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--target")) {
            target = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--last")) {
            const raw = takeFlagVal(args, &i, "--last") orelse return failUsage("--last requires a value");
            const parsed = std.fmt.parseInt(u16, raw, 10) catch {
                return failUsage(try std.fmt.allocPrint(a, "invalid value '{s}' for '--last <LAST>'", .{raw}));
            };
            if (parsed == 0) return failUsage("invalid value '0' for '--last <LAST>'");
            last = parsed;
        } else if (std.mem.eql(u8, arg, "--problems-only")) {
            problems_only = true;
        } else if (matchFlagName(arg, "--format")) {
            const raw = takeFlagVal(args, &i, "--format") orelse return failUsage("--format requires a value");
            if (std.mem.eql(u8, raw, "text")) {
                json_fmt = false;
            } else if (std.mem.eql(u8, raw, "json")) {
                json_fmt = true;
            } else {
                return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --format", .{raw}));
            }
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    if (target) |t| {
        switch (try s.targetOrErr(a, t)) {
            .ok => {},
            .err => |msg| return failUsage(msg),
        }
    }

    const root = s.filesystems.log_root;
    const runs = switch (try summary_mod.selectedRuns(a, root, target, last, problems_only)) {
        .ok => |r| r,
        .err => |e| return failWith(eb.Exit.failed, e),
    };
    if (runs.len == 0) {
        const what: []const u8 = if (problems_only) "no problematic runs under" else "no runs under";
        eb.logPrint("INFO [status] {s}: {s} {s}", .{ target orelse "-", what, root });
    }

    const output = if (json_fmt)
        try summary_mod.statusJson(a, root, runs)
    else
        try summary_mod.statusText(a, runs);
    if (try eb.writeStdoutChecked(a, output)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: metrics ----------

fn cmdMetrics(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var result_path: ?[]const u8 = env_map.get("EB_PIPELINE_RESULT");
    var json_fmt = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline metrics [OPTIONS] --result <RESULT>\n\nOptions:\n      --result <RESULT>  Run result JSON file [env: EB_PIPELINE_RESULT=]\n      --format <FORMAT>  Output format: prometheus or json [default: prometheus]\n  -h, --help             Print help\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--result")) {
            result_path = takeFlagVal(args, &i, "--result") orelse return failUsage("--result requires a value");
        } else if (matchFlagName(arg, "--format")) {
            const raw = takeFlagVal(args, &i, "--format") orelse return failUsage("--format requires a value");
            if (std.mem.eql(u8, raw, "prometheus")) {
                json_fmt = false;
            } else if (std.mem.eql(u8, raw, "json")) {
                json_fmt = true;
            } else {
                return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --format", .{raw}));
            }
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    const rp = result_path orelse return failUsage("the following required arguments were not provided:\n  --result <RESULT>");
    const loaded = switch (try eb.readJsonOutput(a, rp, "eb-pipeline run")) {
        .ok => |l| l,
        .err => |e| return failUsage(e),
    };
    const st = switch (try metrics_mod.fromResult(a, loaded.parsed.value)) {
        .ok => |s| s,
        .err => |e| return failUsage(e),
    };
    const out = if (json_fmt)
        try metrics_mod.statusJson(a, &st)
    else
        try metrics_mod.prometheus(a, &st);
    if (try eb.writeStdoutChecked(a, out)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Summary & Signal Helpers ----------

fn signalOutranks(run_code: i32, msg: []const u8) u8 {
    if (run_code == @as(i32, eb.Exit.sigint)) return failWith(eb.Exit.sigint, msg);
    if (run_code == @as(i32, eb.Exit.sigterm)) return failWith(eb.Exit.sigterm, msg);
    return failWith(eb.Exit.failed, msg);
}

fn writeSummary(
    a: Allocator,
    s: *const schema.Site,
    res: *const run_mod.RunResult,
    command: []const u8,
    result_path: ?[]const u8,
    watch_json: ?std.json.Value,
    offline_wrapper: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !?[]u8 {
    const dir = run_mod.runDir(res);
    const entry = try run_mod.toSummaryEntry(a, res, command, result_path, watch_json);
    switch (try summary_mod.record(a, s.site.name, entry, dir)) {
        .ok => {
            eb.logPrint("INFO [summary] {s}: {s} and {s} written in {s}", .{ res.target, summary_mod.JSON, summary_mod.HTML, dir });
            const sum_path = try std.fs.path.join(a, &.{ dir, summary_mod.JSON });
            notify_mod.send(a, s, res.target, res.exit_code, sum_path, offline_wrapper, env_map, envp);
            return null;
        },
        .err => |e| return try std.fmt.allocPrint(a, "cannot write run summary: {s}", .{e}),
    }
}

fn writeSummaryWithPendingSignal(
    a: Allocator,
    s: *const schema.Site,
    res: *run_mod.RunResult,
    command: []const u8,
    result_path: ?[]const u8,
    watch_json: ?std.json.Value,
    offline_wrapper: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !?[]u8 {
    run_mod.applyPendingSignal(&res.exit_code, &res.interrupted_by);
    const err = try writeSummary(a, s, res, command, result_path, watch_json, offline_wrapper, env_map, envp);
    run_mod.applyPendingSignal(&res.exit_code, &res.interrupted_by);
    return err;
}

// ---------- Subcommand: run ----------

fn cmdRun(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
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
    var result_path: ?[]const u8 = null;
    var plan_out: ?[]const u8 = null;
    var metrics_file: ?[]const u8 = null;
    var shard_plan: ?[]const u8 = null;
    var dry_run = false;
    var oom_preflight = false;
    var oom_node: ?[]const u8 = null;
    var resume_result: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline run [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --list <LIST>              Build list or easystack [env: EB_PIPELINE_LIST=]\n      --package-plan <DIR>       Package plan directory\n      --verify-package-plan      Verify package plan checksums\n      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]\n      --build-type <BUILD_TYPE>  Build type [env: EB_PIPELINE_BUILD_TYPE=]\n      --run-id <RUN_ID>          Run identifier [env: EB_PIPELINE_RUN_ID=]\n      --log-stamp <LOG_STAMP>    Log directory stamp [env: EB_PIPELINE_LOG_STAMP=]\n      --result <FILE>            Write run result JSON to FILE\n      --plan-out <FILE>          Write plan JSON to FILE before running\n      --metrics-file <FILE>      Write Prometheus metrics textfile to FILE\n      --shard-plan <DIR>         Precomputed shard plan directory\n      --dry-run                  Print planned commands without executing\n      --oom-preflight            Check for known OOM recipes before building\n      --node <SPEC>              Node memory spec for --oom-preflight\n      --resume-result <FILE>     Resume from a previous run result JSON\n      --offline-bundle <DIR>     Offline bundle directory\n      --require-offline          Refuse to run without an offline bundle\n  -h, --help                     Print help\n");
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
        } else if (matchFlagName(arg, "--result")) {
            result_path = takeFlagVal(args, &i, "--result") orelse return failUsage("--result requires a value");
        } else if (matchFlagName(arg, "--plan-out")) {
            plan_out = takeFlagVal(args, &i, "--plan-out") orelse return failUsage("--plan-out requires a value");
        } else if (matchFlagName(arg, "--metrics-file")) {
            metrics_file = takeFlagVal(args, &i, "--metrics-file") orelse return failUsage("--metrics-file requires a value");
        } else if (matchFlagName(arg, "--shard-plan")) {
            shard_plan = takeFlagVal(args, &i, "--shard-plan") orelse return failUsage("--shard-plan requires a value");
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--oom-preflight")) {
            oom_preflight = true;
        } else if (matchFlagName(arg, "--node")) {
            oom_node = takeFlagVal(args, &i, "--node") orelse return failUsage("--node requires a value");
        } else if (matchFlagName(arg, "--resume-result")) {
            resume_result = takeFlagVal(args, &i, "--resume-result") orelse return failUsage("--resume-result requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (dry_run and resume_result != null) return failUsage("the argument '--dry-run' cannot be used with '--resume-result <FILE>'");
    if (oom_preflight and oom_node == null) return failUsage("--oom-preflight requires --node");
    if (oom_node != null and !oom_preflight) return failUsage("--node requires --oom-preflight");

    if (list_from_cli and pkg_from_cli) return failUsage("--list cannot be used with --package-plan");
    if (list_from_cli) pkg_plan_path = null;
    if (pkg_from_cli) list_path = null;
    if (list_path != null and pkg_plan_path != null) return failUsage("--list cannot be used with --package-plan");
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
    if (validateOptionValue("--node", oom_node)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));

    if (list_path) |lp| {
        if (!std.unicode.utf8ValidateSlice(lp)) return failUsage("--list path is not valid UTF-8 and cannot be represented in JSON");
    }
    if (pkg_plan_path) |pp| {
        if (!std.unicode.utf8ValidateSlice(pp)) return failUsage("--package-plan path is not valid UTF-8 and cannot be represented in JSON");
    }

    const source_inputs = [_]eb.NamedInput{
        .{ .option = "--site", .path = sp },
        .{ .option = "--list", .path = list_path },
    };
    if (try eb.refuseOutputAlias(a, "--result", result_path, &source_inputs)) |e| return failUsage(e);
    if (plan_out) |po| {
        if (std.mem.eql(u8, po, "-")) return failUsage("--plan-out must name a file");
        const po_inputs = [_]eb.NamedInput{
            .{ .option = "--site", .path = sp },
            .{ .option = "--list", .path = list_path },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--metrics-file", .path = metrics_file },
            .{ .option = "--resume-result", .path = resume_result },
        };
        if (try eb.refuseOutputAlias(a, "--plan-out", po, &po_inputs)) |e| return failUsage(e);
    }
    if (metrics_file) |mf| {
        const mf_inputs = [_]eb.NamedInput{
            .{ .option = "--site", .path = sp },
            .{ .option = "--list", .path = list_path },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--resume-result", .path = resume_result },
        };
        if (try eb.refuseOutputAlias(a, "--metrics-file", mf, &mf_inputs)) |e| return failUsage(e);
    }

    if (log_stamp) |st| {
        if (!eb.isLogStamp(st)) {
            return failUsage(try std.fmt.allocPrint(a, "--log-stamp `{s}` is not a UTC time as YYYYMMDD_HHMMSS", .{st}));
        }
    }

    var s = switch (try site_mod.load(a, sp, env_map)) {
        .ok => |st| st,
        .err => |m| return failUsage(m),
    };
    const errs = try site_mod.validate(a, &s, null);
    if (errs.len > 0) {
        var licence_only = true;
        for (errs) |e| {
            eb.logPrint("ERROR [check] {s}: {s}", .{ s.site.name, e });
            if (!std.mem.startsWith(u8, e, "licences")) licence_only = false;
        }
        const code: u8 = if (licence_only) eb.Exit.refused else eb.Exit.usage;
        return failWith(code, try std.fmt.allocPrint(a, "{d} problem(s) in the site file", .{errs.len}));
    }
    try physicalLogRoot(a, &s);

    const target = switch (try s.targetOrErr(a, tn)) {
        .ok => |t| t,
        .err => |msg| return failUsage(msg),
    };

    const sources = s.sourcesOn();
    if (offline_bundle) |ob| {
        if (zc.fsx.statAt(zc.fsx.cwd, ob, false)) |_| {
            return failUsage("--offline-bundle must name an absent path for run");
        } else |err| switch (err) {
            error.NotFound => {},
            else => return failUsage("--offline-bundle must name an absent path for run"),
        }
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

    const eff_stamp = log_stamp orelse try eb.nowUtcStamp(a);
    const eff_run_id = run_id orelse eff_stamp;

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

    if (!dry_run) {
        if (try tools.checkVersions(a, &s, false, env_map, envp)) |prob| {
            return failUsage(prob);
        }
        if (offline_bundle != null) {
            if (try tools.checkOne(a, &s, .eb_stack, true, env_map, envp)) |prob| {
                return failUsage(prob);
            }
        }
    }

    run_mod.installHandlers();
    const before: ?watch_mod.Listings = if (!dry_run and s.watchOn() != null)
        try watch_mod.listings(a, &planner, lines)
    else
        null;

    const saved_units: ?[]const plan_mod.Unit = if (shard_plan) |spd| switch (try plan_mod.readUnits(a, spd)) {
        .ok => |u| u,
        .err => |f| return failWith(f.code, f.msg),
    } else null;

    var prior_val: ?resume_mod.Prior = null;
    var resume_refused: ?[]const u8 = null;
    if (resume_result) |rp| {
        if (!dry_run) {
            if (s.resumeOn() == null) return failUsage("--resume-result needs [resume] enabled = true");
            switch (try resume_mod.load(a, rp)) {
                .ok => |p| prior_val = p,
                .err => |e| {
                    if (e.code == eb.Exit.refused) {
                        resume_refused = e.msg;
                    } else {
                        return failWith(e.code, e.msg);
                    }
                },
            }
        }
    }

    const started_at = try eb.nowUtcRfc3339(a);
    const began = eb.monoNanos();
    var res = try run_mod.run(a, &planner, lines, &.{
        .dry_run = dry_run,
        .shard_units = saved_units,
        .oom_node = oom_node,
        .resume_prior = if (prior_val) |*pv| pv else null,
        .resume_refused = resume_refused,
        .plan_out = plan_out,
        .site_path = sp,
        .list_path = list_path,
    }, env_map, envp);

    if (res.message) |m| {
        eb.logPrint("ERROR [run] {s}: {s}", .{ tn, m });
    }

    if (!dry_run and res.exit_code == 0) {
        if (s.sbomOn()) |conf| {
            switch (try sbom_mod.store(a, &s, conf, run_mod.runDir(&res), env_map, envp)) {
                .ok => |p| eb.logPrint("INFO [sbom] {s}: wrote {s}", .{ tn, p }),
                .err => |f| {
                    eb.logPrint("ERROR [sbom] {s}: {s}", .{ tn, f.msg });
                    res.message = f.msg;
                    res.exit_code = f.code;
                },
            }
        }
    }

    if (!dry_run) {
        res.started_at = started_at;
        res.ended_at = try eb.nowUtcRfc3339(a);
        const now = eb.monoNanos();
        res.duration_seconds = run_mod.seconds(if (now >= began) now - began else 0);

        if (before) |*b| {
            watch_mod.recordRun(a, &planner, lines, &res, b, env_map, envp);
        }

        var output_errors: std.ArrayList([]const u8) = .empty;
        if (try writeSummaryWithPendingSignal(a, &s, &res, "run", result_path, null, planner.offline_wrapper, env_map, envp)) |err_msg| {
            try output_errors.append(a, err_msg);
        }

        const res_json = try run_mod.runResultToJson(a, &res);
        if (result_path) |rp| {
            if (try writeTextOrFile(a, res_json, rp)) |e| {
                try output_errors.append(a, e);
            }
        }
        if (metrics_file) |mf| {
            if (std.json.parseFromSlice(std.json.Value, a, res_json, .{})) |parsed| {
                switch (try metrics_mod.fromResult(a, parsed.value)) {
                    .ok => |st| {
                        const prom = try metrics_mod.prometheus(a, &st);
                        if (try eb.writeAtomic(a, mf, prom)) |e| {
                            try output_errors.append(a, try std.fmt.allocPrint(a, "cannot write metrics {s}: {s}", .{ mf, e }));
                        }
                    },
                    .err => |e| try output_errors.append(a, e),
                }
            } else |err| {
                try output_errors.append(a, try std.fmt.allocPrint(a, "cannot parse result JSON for metrics: {s}", .{@errorName(err)}));
            }
        }
        if (output_errors.items.len > 0) {
            const joined = try std.mem.join(a, "; ", output_errors.items);
            return signalOutranks(res.exit_code, joined);
        }
    }

    return @intCast(@mod(res.exit_code, 256));
}

// ---------- Subcommand: verify ----------

fn cmdVerify(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var list_path: ?[]const u8 = env_map.get("EB_PIPELINE_LIST");
    var list_from_cli = false;
    var recorded_list = false;
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var from_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Recompute the input record and check its inclusion proof\n\nUsage: eb-pipeline verify [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE> --from <FROM>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --list <LIST>              Build list file, or an EasyBuild easystack [env: EB_PIPELINE_LIST=]\n      --recorded-list            Read the list path recorded in the plan or result\n      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]\n      --build-type <BUILD_TYPE>  Build type name [env: EB_PIPELINE_BUILD_TYPE=]\n      --from <FROM>              Plan or result JSON that holds `input_attestation`\n  -h, --help                     Print help\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--list")) {
            list_path = takeFlagVal(args, &i, "--list") orelse return failUsage("--list requires a value");
            list_from_cli = true;
        } else if (std.mem.eql(u8, arg, "--recorded-list")) {
            recorded_list = true;
        } else if (matchFlagName(arg, "--target")) {
            target_name = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--build-type")) {
            build_type = takeFlagVal(args, &i, "--build-type") orelse return failUsage("--build-type requires a value");
        } else if (matchFlagName(arg, "--from")) {
            from_path = takeFlagVal(args, &i, "--from") orelse return failUsage("--from requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (list_from_cli and recorded_list) {
        return failUsage("the argument '--list <LIST>' cannot be used with '--recorded-list'");
    }
    if (!recorded_list and list_path == null) {
        return failUsage("the following required arguments were not provided:\n  --list <LIST>");
    }

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    _ = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");
    const fp = from_path orelse return failUsage("the following required arguments were not provided:\n  --from <FROM>");

    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const conf = s.attestOn() orelse return failUsage("verify needs [attest] enabled = true");

    const loaded = switch (try eb.readJsonOutput(a, fp, "eb-pipeline plan or run")) {
        .ok => |l| l,
        .err => |e| return failUsage(e),
    };
    if (loaded.parsed.value != .object) return failUsage(try std.fmt.allocPrint(a, "{s} is not a JSON object", .{fp}));
    const doc_obj = loaded.parsed.value.object;
    const att_val = doc_obj.get("input_attestation") orelse {
        return failWith(eb.Exit.refused, try std.fmt.allocPrint(a, "{s} has no input_attestation", .{fp}));
    };
    const stored = switch (try attest_mod.parseInputAttestation(a, att_val)) {
        .ok => |v| v,
        .err => |e| return failUsage(try std.fmt.allocPrint(a, "{s} input_attestation is not a record and a proof: {s}", .{ fp, e })),
    };

    const lp: []const u8 = if (recorded_list) blk: {
        const lv = doc_obj.get("list") orelse return failUsage(try std.fmt.allocPrint(a, "{s} has no string `list` for --recorded-list", .{fp}));
        if (lv != .string) return failUsage(try std.fmt.allocPrint(a, "{s} has no string `list` for --recorded-list", .{fp}));
        break :blk lv.string;
    } else list_path.?;

    const lines: []const list_mod.ListLine = if (easystack.isEasystack(lp)) blk: {
        switch (try easystack.read(a, lp)) {
            .ok => |ls| break :blk ls,
            .err => |msg| return failUsage(msg),
        }
    } else blk: {
        const text = eb.readTextFile(a, lp, 32 * 1024 * 1024) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return failUsage(try std.fmt.allocPrint(a, "cannot read list {s}: {s}", .{ lp, detail }));
        };
        switch (try list_mod.parseList(a, text)) {
            .ok => |ls| break :blk ls,
            .err => |msg| return failUsage(msg),
        }
    };

    if (lines.len == 0) return failUsage(try std.fmt.allocPrint(a, "list {s} holds no lines", .{lp}));
    switch (try s.targetOrErr(a, tn)) {
        .ok => {},
        .err => return failUsage(try std.fmt.allocPrint(a, "no target {s}", .{tn})),
    }

    const req: attest_mod.Request = .{
        .site = &s,
        .attest = conf,
        .site_path = sp,
        .list_path = lp,
        .lines = lines,
        .target = tn,
    };
    switch (try attest_mod.verify(a, &req, &stored, env_map, envp)) {
        .ok => {},
        .err => |f| return failWith(f.code, f.msg),
    }

    const msg = try std.fmt.allocPrint(a, "verified input record {s}\n", .{stored.record_sha256});
    if (try eb.writeStdoutChecked(a, msg)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: watch ----------

fn failWatch(work: []const u8, retain: *bool, code: u8, msg: []const u8) u8 {
    if (std.mem.indexOf(u8, msg, work) != null) retain.* = true;
    return failWith(code, msg);
}

fn cmdWatch(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var run_id: ?[]const u8 = env_map.get("EB_PIPELINE_RUN_ID");
    var log_stamp: ?[]const u8 = env_map.get("EB_PIPELINE_LOG_STAMP");
    var dry_run = false;
    var adopt = false;
    var plan_out: ?[]const u8 = null;
    var result_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            if (try eb.writeStdoutChecked(a, WATCH_HELP)) |e| return failWith(eb.Exit.failed, e);
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--target")) {
            target_name = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--build-type")) {
            build_type = takeFlagVal(args, &i, "--build-type") orelse return failUsage("--build-type requires a value");
        } else if (matchFlagName(arg, "--run-id")) {
            run_id = takeFlagVal(args, &i, "--run-id") orelse return failUsage("--run-id requires a value");
        } else if (matchFlagName(arg, "--log-stamp")) {
            log_stamp = takeFlagVal(args, &i, "--log-stamp") orelse return failUsage("--log-stamp requires a value");
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--adopt")) {
            adopt = true;
        } else if (matchFlagName(arg, "--plan-out")) {
            plan_out = takeFlagVal(args, &i, "--plan-out") orelse return failUsage("--plan-out requires a value");
        } else if (matchFlagName(arg, "--result")) {
            result_path = takeFlagVal(args, &i, "--result") orelse return failUsage("--result requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    const bt = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");

    if (validateOptionValue("--build-type", bt)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    if (validateOptionValue("--run-id", run_id)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    if (log_stamp) |st| {
        if (!eb.isLogStamp(st)) {
            return failUsage(try std.fmt.allocPrint(a, "--log-stamp `{s}` is not a UTC time as YYYYMMDD_HHMMSS", .{st}));
        }
    }

    const po_inputs = [_]eb.NamedInput{
        .{ .option = "--site", .path = sp },
        .{ .option = "--result", .path = result_path },
    };
    if (try eb.refuseOutputAlias(a, "--plan-out", plan_out, &po_inputs)) |e| return failUsage(e);
    const res_inputs = [_]eb.NamedInput{
        .{ .option = "--site", .path = sp },
    };
    if (try eb.refuseOutputAlias(a, "--result", result_path, &res_inputs)) |e| return failUsage(e);

    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const orig_target = switch (try s.targetOrErr(a, tn)) {
        .ok => |t| t,
        .err => |msg| return failUsage(msg),
    };
    const conf = s.watchOn() orelse {
        return failWith(eb.Exit.refused, "the site has no [watch] table, or it is disabled, so no install is recorded to watch");
    };

    const eff_stamp = log_stamp orelse try eb.nowUtcStamp(a);
    const eff_run_id = run_id orelse eff_stamp;
    var watch_target = orig_target.*;
    watch_target.select = null;

    const scope: resolve.Scope = .{
        .site = &s,
        .site_file = try siteFileCanonical(a, sp),
        .target = &watch_target,
        .build_type = bt,
        .run_id = eff_run_id,
        .log_stamp = eff_stamp,
        .self_bin = "eb-pipeline",
    };
    const log_dir = try scope.logDir(a);
    const list_file = try std.fmt.allocPrint(a, "{s}/watch.list", .{log_dir});
    const planner = plan_mod.Planner.init(scope, list_file);
    const name = watch_target.name;

    const state_dir = (try planner.scope.watchStateDir(a)).?;
    run_mod.installHandlers();
    const lock_fd = switch (try watch_mod.hold(a, state_dir, name)) {
        .ok => |fd| fd,
        .err => |f| return failWith(f.code, f.msg),
    };
    defer zc.sys.close(lock_fd);

    const work = switch (try watch_mod.workDir(a, &planner, "plan")) {
        .ok => |w| w,
        .err => |f| return failWith(f.code, f.msg),
    };
    var retain_scratch = false;
    defer if (!retain_scratch) eb.removeTree(a, work);

    const probed = switch (try watch_mod.probe(a, &planner, work, env_map)) {
        .ok => |v| v,
        .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
    };
    const pr = probed.probe;
    const probed_env = probed.env;

    const revision = switch (try watch_mod.revisionOf(a, &pr)) {
        .ok => |r| r,
        .err => |f| return failWith(f.code, f.msg),
    };
    if (try watch_mod.checkDirs(a, &pr)) |f| return failWith(f.code, f.msg);

    if (!adopt) {
        if (pr.repository) |repo| {
            const versions = try eessi_mod.versionsDir(a, repo);
            const newer_opt = eessi_mod.newerGeneration(a, versions, pr.version) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return failWith(eb.Exit.tempfail, try std.fmt.allocPrint(a, "cannot list {s}: {s}", .{ versions, detail }));
            };
            if (newer_opt) |newer| {
                return failWith(eb.Exit.tempfail, try std.fmt.allocPrint(
                    a,
                    "EESSI {s} is a directory under {s}, and the module environment of target {s} loads {s}; watch detects that and does not ask eb-stack for a rebuild set",
                    .{ newer, versions, name, pr.version },
                ));
            }
        }
    }

    const at_str = if (revision) |r| try std.fmt.allocPrint(a, " at revision {d}", .{r}) else "";
    const eessi_now = try std.fmt.allocPrint(a, "EESSI {s} {s}{s}", .{ pr.version, pr.software_subdir, at_str });
    const local_dir = try watch_mod.localModulesDir(a, &planner);

    if (adopt) {
        const local_slice = [_][]const u8{local_dir};
        var found = try eessi_mod.scan(a, &local_slice);
        found.sort();

        var installs: std.ArrayList(watch_mod.ToRecord) = .empty;
        for (found.entries.items) |ent| {
            const m = ent.value;
            const ec = m.easyconfig orelse continue;
            const ec_base = if (std.mem.lastIndexOfScalar(u8, ec, '/')) |idx| ec[idx + 1 ..] else ec;
            try installs.append(a, .{
                .module = m.name,
                .easyconfig = ec_base,
                .args = &.{},
                .how = "adopted",
            });
        }
        if (found.entries.items.len > installs.items.len) {
            eb.logPrint("INFO [watch] {s}: {d} module(s) in {s} have no easyconfig in their install and are not adopted", .{ name, found.entries.items.len - installs.items.len, local_dir });
        }
        if (dry_run) {
            var out_buf: std.ArrayList(u8) = .empty;
            for (installs.items) |inst| {
                try out_buf.appendSlice(a, inst.module);
                try out_buf.append(a, '\n');
            }
            if (try eb.writeStdoutChecked(a, out_buf.items)) |e| return failWith(eb.Exit.failed, e);
            eb.logPrint("INFO [watch] {s}: dry run: would adopt {d} against {s}", .{ name, installs.items.len, eessi_now });
            return eb.Exit.ok;
        }
        if (try watch_mod.needEbStack(a, &s, env_map, envp)) |f| return failWith(f.code, f.msg);
        const names = switch (try watch_mod.record(a, &planner, work, &pr, revision, installs.items, true, env_map)) {
            .ok => |n| n,
            .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
        };
        const joined = try std.mem.join(a, ", ", names);
        eb.logPrint("INFO [watch] {s}: adopted {d} against {s}: {s}", .{ name, names.len, eessi_now, joined });
        return eb.Exit.ok;
    }

    const state = switch (try watch_mod.load(a, state_dir, name)) {
        .ok => |st| st,
        .err => |e| return failWith(eb.Exit.failed, e),
    };
    if (state.installs.count() == 0) {
        const st_path = try watch_mod.statePath(a, state_dir, name);
        eb.logPrint("WARN [watch] {s}: no install is recorded in {s}: a run with [watch] records what it builds, and watch --adopt what is installed", .{ name, st_path });
        return eb.Exit.ok;
    }

    const other = try watch_mod.otherEessi(a, &state, &pr);
    if (other.len > 0) {
        if (dry_run) {
            var width: usize = 0;
            for (other) |item| width = @max(width, item.module.len);
            var out_buf: std.ArrayList(u8) = .empty;
            for (other) |item| {
                try out_buf.appendSlice(a, item.module);
                var pad = width - item.module.len;
                while (pad > 0) : (pad -= 1) try out_buf.append(a, ' ');
                try out_buf.print(a, "  built against EESSI {s} {s}\n", .{ item.install.eessi_version, item.install.software_subdir });
            }
            if (try eb.writeStdoutChecked(a, out_buf.items)) |e| return failWith(eb.Exit.failed, e);
        }
        const first = other[0].install;
        return failWith(eb.Exit.refused, try std.fmt.allocPrint(
            a,
            "the module environment of target {s} loads EESSI {s} {s}, and {d} of {d} recorded installs were built against EESSI {s} {s}; a rebuild in place would mix the two: build the stack for the new EESSI (eb-stack stack gap lists what it lacks), then record it with watch --adopt",
            .{ name, pr.version, pr.software_subdir, other.len, state.installs.count(), first.eessi_version, first.software_subdir },
        ));
    }

    var abi_now: ?watch_mod.AbiBaseline = null;
    var abi_fields: []watch_mod.AbiFieldChange = &.{};
    if (conf.abi_drift) |*ac| {
        if (ac.enabled) {
            const now_b = switch (try watch_mod.abiBaseline(a, &planner, work, ac, env_map)) {
                .ok => |b| b,
                .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
            };
            abi_fields = try watch_mod.abiChanges(a, ac, &state, &now_b);
            abi_now = now_b;
        }
    }
    const abi_needs_update = if (abi_now) |*an| blk: {
        if (state.abi_baseline) |*sb| break :blk !sb.eql(an);
        break :blk true;
    } else false;

    if (watch_mod.unchangedAt(a, &state, &pr, revision) and abi_fields.len == 0 and !abi_needs_update) {
        const doc = try watch_mod.PlanDoc.unchanged(a, name, &pr, revision, &state);
        if (plan_out) |po| {
            const dj = try watch_mod.planDocToJson(a, &doc);
            if (try writeTextOrFile(a, dj, po)) |e| return failWith(eb.Exit.failed, e);
        }
        const txt = try doc.text(a);
        if (dry_run) {
            if (try eb.writeStdoutChecked(a, txt)) |e| return failWith(eb.Exit.failed, e);
        } else {
            var lit = std.mem.splitScalar(u8, txt, '\n');
            while (lit.next()) |line| {
                if (line.len > 0) eb.logPrint("INFO [watch] {s}: {s}", .{ name, line });
            }
        }
        return eb.Exit.ok;
    }

    const verdicts = try watch_mod.assess(a, &state, pr.modules_dirs, local_dir, conf.rebuild_review);
    var staged: ?watch_mod.Universe = null;
    if (abi_fields.len > 0) {
        if (try watch_mod.needEbStack(a, &s, env_map, envp)) |f| return failWith(f.code, f.msg);
        var fnames: std.ArrayList([]const u8) = .empty;
        for (abi_fields) |af| try fnames.append(a, af.field);
        const fjoined = try std.mem.join(a, ", ", fnames.items);
        eb.logPrint("INFO [watch] {s}: host ABI changed in {d} field(s): {s}", .{ name, abi_fields.len, fjoined });
        const eessi_mods = try eessi_mod.scan(a, pr.modules_dirs);
        const local_slice = [_][]const u8{local_dir};
        const local_mods = try eessi_mod.scan(a, &local_slice);
        const u = switch (try watch_mod.stage(a, work, &eessi_mods, &local_mods)) {
            .ok => |uv| uv,
            .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
        };
        if (try watch_mod.applyAbiChanges(a, &planner, work, &u, verdicts, abi_fields, conf.rebuild_review, pr.software_subdir, env_map)) |f| {
            return failWatch(work, &retain_scratch, f.code, f.msg);
        }
        staged = u;
    }

    var any_rebuild = false;
    for (verdicts) |v| {
        if (std.mem.eql(u8, v.action, "rebuild")) {
            any_rebuild = true;
            break;
        }
    }

    var doc = watch_mod.PlanDoc.new(name, &pr, revision, verdicts);
    if (any_rebuild) {
        if (try watch_mod.needEbStack(a, &s, env_map, envp)) |f| {
            if (plan_out) |po| {
                const dj = try watch_mod.planDocToJson(a, &doc);
                if (try writeTextOrFile(a, dj, po)) |e| return failWith(eb.Exit.failed, e);
            }
            const txt = try doc.text(a);
            if (dry_run) {
                if (try eb.writeStdoutChecked(a, txt)) |e| return failWith(eb.Exit.failed, e);
            } else {
                var lit = std.mem.splitScalar(u8, txt, '\n');
                while (lit.next()) |line| {
                    if (line.len > 0) eb.logPrint("INFO [watch] {s}: {s}", .{ name, line });
                }
            }
            return failWith(f.code, try std.fmt.allocPrint(
                a,
                "{s}; without it neither the order of the rebuild nor the installs that depend on it are known, and nothing is rebuilt",
                .{f.msg},
            ));
        }

        const u = if (staged) |su| su else blk: {
            const eessi_mods = try eessi_mod.scan(a, pr.modules_dirs);
            const local_slice = [_][]const u8{local_dir};
            const local_mods = try eessi_mod.scan(a, &local_slice);
            break :blk switch (try watch_mod.stage(a, work, &eessi_mods, &local_mods)) {
                .ok => |uv| uv,
                .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
            };
        };

        if (try watch_mod.cascade(a, &planner, work, &u, verdicts, conf.rebuild_review, pr.software_subdir, env_map)) |f| {
            return failWatch(work, &retain_scratch, f.code, f.msg);
        }

        var vanished = false;
        for (verdicts) |v| {
            if (std.mem.eql(u8, v.action, "rebuild")) {
                for (v.changes.items) |c| {
                    if (std.mem.eql(u8, c.change, "vanished")) {
                        vanished = true;
                        break;
                    }
                }
            }
        }
        const robot = if (vanished) try watch_mod.robotTrees(a, conf, &probed_env) else &[_][]const u8{};
        if (vanished and robot.len == 0) {
            doc = watch_mod.PlanDoc.new(name, &pr, revision, verdicts);
            if (plan_out) |po| {
                const dj = try watch_mod.planDocToJson(a, &doc);
                if (try writeTextOrFile(a, dj, po)) |e| return failWith(eb.Exit.failed, e);
            }
            const txt = try doc.text(a);
            if (dry_run) {
                if (try eb.writeStdoutChecked(a, txt)) |e| return failWith(eb.Exit.failed, e);
            } else {
                var lit = std.mem.splitScalar(u8, txt, '\n');
                while (lit.next()) |line| {
                    if (line.len > 0) eb.logPrint("INFO [watch] {s}: {s}", .{ name, line });
                }
            }
            return failWith(eb.Exit.refused, "a dependency vanished from EESSI, and eb-stack has no easyconfig tree to plan its local build from: set [watch] easyconfigs, or load EasyBuild in [modules] init");
        }

        const ordered = switch (try watch_mod.order(a, &planner, work, &u, verdicts, robot, env_map)) {
            .ok => |o| o,
            .err => |f| return failWatch(work, &retain_scratch, f.code, f.msg),
        };
        doc = watch_mod.PlanDoc.new(name, &pr, revision, verdicts);
        doc.rebuild = ordered;
    }

    const doc_json = try watch_mod.planDocToJson(a, &doc);
    if (plan_out) |po| {
        if (try writeTextOrFile(a, doc_json, po)) |e| return failWith(eb.Exit.failed, e);
    }

    if (!conf.rebuild_review) {
        for (doc.installs) |v| {
            if (std.mem.eql(u8, v.action, "keep")) {
                for (v.changes.items) |c| {
                    if (std.mem.eql(u8, c.class, "review")) {
                        eb.logPrint("WARN [watch] {s}: {s} kept although {s} {s} ({s}), as rebuild_review = false", .{ name, v.module, c.module, c.change, c.class });
                        break;
                    }
                }
            }
        }
    }

    const doc_txt = try doc.text(a);
    if (dry_run) {
        if (try eb.writeStdoutChecked(a, doc_txt)) |e| return failWith(eb.Exit.failed, e);
        if (doc.rebuild.len > 0) {
            eb.logPrint("INFO [watch] {s}: dry run: nothing rebuilt; eb-stack's files are in {s}", .{ name, work });
            retain_scratch = true;
        }
        return eb.Exit.ok;
    } else {
        var lit = std.mem.splitScalar(u8, doc_txt, '\n');
        while (lit.next()) |line| {
            if (line.len > 0) eb.logPrint("INFO [watch] {s}: {s}", .{ name, line });
        }
    }

    if (doc.rebuild.len == 0) {
        switch (try watch_mod.settle(a, &planner, &pr, revision, doc.installs, null, if (abi_now) |*ab| ab else null, env_map)) {
            .ok => {},
            .err => |f| eb.logPrint("WARN [watch] {s}: record not updated: {s}", .{ name, f.msg }),
        }
        return eb.Exit.ok;
    }

    native_exec.mkdirAllNative(a, log_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ log_dir, detail }));
    };

    var rebuild_list_buf: std.ArrayList(u8) = .empty;
    for (doc.rebuild) |line| {
        try rebuild_list_buf.appendSlice(a, line);
        try rebuild_list_buf.append(a, '\n');
    }
    if (try eb.writeAtomic(a, list_file, rebuild_list_buf.items)) |e| {
        return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ list_file, e }));
    }
    const watch_plan_path = try std.fs.path.join(a, &.{ log_dir, "watch-plan.json" });
    if (try eb.writeAtomic(a, watch_plan_path, doc_json)) |e| {
        return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ watch_plan_path, e }));
    }

    const lines = switch (try list_mod.parseList(a, rebuild_list_buf.items)) {
        .ok => |ls| ls,
        .err => |msg| return failUsage(msg),
    };
    if (try tools.checkVersions(a, &s, false, env_map, envp)) |prob| {
        return failUsage(prob);
    }

    const before = try watch_mod.listings(a, &planner, lines);
    const started_at = try eb.nowUtcRfc3339(a);
    const began = eb.monoNanos();
    var res = try run_mod.run(a, &planner, lines, &.{
        .dry_run = false,
        .site_path = sp,
        .list_path = list_file,
    }, env_map, envp);
    res.started_at = started_at;
    res.ended_at = try eb.nowUtcRfc3339(a);
    const now = eb.monoNanos();
    res.duration_seconds = run_mod.seconds(if (now >= began) now - began else 0);

    if (res.message) |m| {
        eb.logPrint("ERROR [run] {s}: {s}", .{ name, m });
    }
    if (res.interrupted_by != null) {
        retain_scratch = true;
    } else {
        const rb: watch_mod.RebuildRef = .{
            .lines = lines,
            .res = &res,
            .before = &before,
        };
        switch (try watch_mod.settle(a, &planner, &pr, revision, doc.installs, rb, if (abi_now) |*ab| ab else null, env_map)) {
            .ok => |names| {
                if (names.len > 0) {
                    const joined = try std.mem.join(a, ", ", names);
                    eb.logPrint("INFO [watch] {s}: recorded {d} against {s}: {s}", .{ name, names.len, eessi_now, joined });
                }
            },
            .err => |f| {
                eb.logPrint("WARN [watch] {s}: record not updated: {s}; the next watch plans from the record as it was", .{ name, f.msg });
            },
        }
    }

    const watch_val: ?std.json.Value = if (std.json.parseFromSlice(std.json.Value, a, doc_json, .{})) |p| p.value else |_| null;
    var output_errors: std.ArrayList([]const u8) = .empty;
    if (try writeSummaryWithPendingSignal(a, &s, &res, "watch", result_path, watch_val, &.{}, env_map, envp)) |e| {
        try output_errors.append(a, e);
    }
    if (result_path) |rp| {
        const res_json = try run_mod.runResultToJson(a, &res);
        if (try writeTextOrFile(a, res_json, rp)) |e| {
            try output_errors.append(a, e);
        }
    }
    if (output_errors.items.len > 0) {
        const joined = try std.mem.join(a, "; ", output_errors.items);
        return signalOutranks(res.exit_code, joined);
    }
    return @intCast(@mod(res.exit_code, 256));
}

// ---------- Subcommand: audit ----------

fn cmdAudit(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var findings: ?[]const u8 = null;
    var cves: std.ArrayList([]const u8) = .empty;
    var strict = false;
    var out_dir: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Run eb-stack vulnerability checks and collect rebuild lists\n\nUsage: eb-pipeline audit [OPTIONS] --site <SITE> --target <TARGET> --out-dir <OUT_DIR>\n\nOptions:\n      --site <SITE>          Site file [env: EB_PIPELINE_SITE=]\n      --target <TARGET>      Target name [env: EB_PIPELINE_TARGET=]\n      --findings <FINDINGS>  Vulnerability scanner CSV for `eb-stack rebuild-set --findings`\n      --cve <CVE>            CVE id to audit. Repeat for multiple advisories\n      --strict               Exit non-zero when eb-stack reports backport items\n      --out-dir <OUT_DIR>    Output directory for audit artifacts and copied rebuild lists\n  -h, --help                 Print help\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (matchFlagName(arg, "--target")) {
            target_name = takeFlagVal(args, &i, "--target") orelse return failUsage("--target requires a value");
        } else if (matchFlagName(arg, "--findings")) {
            findings = takeFlagVal(args, &i, "--findings") orelse return failUsage("--findings requires a value");
        } else if (matchFlagName(arg, "--cve")) {
            const val = takeFlagVal(args, &i, "--cve") orelse return failUsage("--cve requires a value");
            try cves.append(a, val);
        } else if (std.mem.eql(u8, arg, "--strict")) {
            strict = true;
        } else if (matchFlagName(arg, "--out-dir")) {
            out_dir = takeFlagVal(args, &i, "--out-dir") orelse return failUsage("--out-dir requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (findings != null and cves.items.len > 0) return failUsage("--findings cannot be used with --cve");
    if (findings == null and cves.items.len == 0) return failUsage("the following required arguments were not provided:\n  --findings <FINDINGS> | --cve <CVE>");

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    const od = out_dir orelse return failUsage("the following required arguments were not provided:\n  --out-dir <OUT_DIR>");

    for (cves.items) |cve| {
        if (validateOptionValue("--cve", cve)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters", .{opt}));
    }

    const s = switch (try loadValidSite(a, sp, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const target = switch (try s.targetOrErr(a, tn)) {
        .ok => |t| t,
        .err => |msg| return failUsage(msg),
    };

    return switch (try audit_mod.run(a, .{
        .site = &s,
        .site_file = try siteFileCanonical(a, sp),
        .target = target,
        .findings = findings,
        .cves = cves.items,
        .strict = strict,
        .out_dir = od,
    }, env_map, envp)) {
        .ok => |c| c,
        .err => |f| failWith(f.code, f.msg),
    };
}

// ---------- Subcommand: closure ----------

fn cmdClosure(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline closure <publish|verify> [OPTIONS]\n");
        return if (args.len == 0) eb.Exit.usage else eb.Exit.ok;
    }
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "publish")) {
        var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
        var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
        var out_path: ?[]const u8 = null;
        var prefix: ?[]const u8 = null;
        var cpu_target: ?[]const u8 = null;
        var have: ?[]const u8 = null;
        var fmt: ?[]const u8 = null;
        var sign_key: ?[]const u8 = null;
        var grant: ?[]const u8 = null;
        var include_sources = false;
        var include_logs = false;
        var json_flag = false;
        var modules: std.ArrayList([]const u8) = .empty;
        var positional_only = false;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (positional_only) {
                try modules.append(a, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                positional_only = true;
            } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline closure publish --site FILE --out ARCHIVE [OPTIONS] <MODULES>...\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--site")) {
                site_path = takeFlagVal(rest, &i, "--site") orelse return failUsage("--site requires a value");
            } else if (matchFlagName(arg, "--target")) {
                target_name = takeFlagVal(rest, &i, "--target") orelse return failUsage("--target requires a value");
            } else if (matchFlagName(arg, "--out")) {
                out_path = takeFlagVal(rest, &i, "--out") orelse return failUsage("--out requires a value");
            } else if (std.mem.eql(u8, arg, "-o")) {
                if (i + 1 >= rest.len) return failUsage("-o requires a value");
                i += 1;
                out_path = rest[i];
            } else if (matchFlagName(arg, "--prefix")) {
                prefix = takeFlagVal(rest, &i, "--prefix") orelse return failUsage("--prefix requires a value");
            } else if (matchFlagName(arg, "--cpu-target")) {
                cpu_target = takeFlagVal(rest, &i, "--cpu-target") orelse return failUsage("--cpu-target requires a value");
            } else if (matchFlagName(arg, "--have")) {
                have = takeFlagVal(rest, &i, "--have") orelse return failUsage("--have requires a value");
            } else if (matchFlagName(arg, "--format")) {
                fmt = takeFlagVal(rest, &i, "--format") orelse return failUsage("--format requires a value");
            } else if (matchFlagName(arg, "--sign-key")) {
                sign_key = takeFlagVal(rest, &i, "--sign-key") orelse return failUsage("--sign-key requires a value");
            } else if (matchFlagName(arg, "--grant")) {
                grant = takeFlagVal(rest, &i, "--grant") orelse return failUsage("--grant requires a value");
            } else if (std.mem.eql(u8, arg, "--include-sources")) {
                include_sources = true;
            } else if (std.mem.eql(u8, arg, "--include-logs")) {
                include_logs = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                json_flag = true;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            } else {
                try modules.append(a, arg);
            }
        }

        const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
        const op = out_path orelse return failUsage("the following required arguments were not provided:\n  --out <OUT>");
        if (modules.items.len == 0) return failUsage("the following required arguments were not provided:\n  <MODULES>...");

        const s = switch (try loadValidSite(a, sp, null, env_map)) {
            .ok => |st| st,
            .err => |e| return failWith(e.code, e.msg),
        };
        const report = switch (try closure_mod.publish(a, &.{
            .site = &s,
            .target = target_name,
            .modules = modules.items,
            .out = op,
            .prefix = prefix,
            .cpu_target = cpu_target,
            .have = have,
            .format = fmt,
            .sign_key = sign_key,
            .grant = grant,
            .include_sources = include_sources,
            .include_logs = include_logs,
        }, env_map, envp)) {
            .ok => |r| r,
            .err => |f| return failWith(f.code, f.msg),
        };

        if (json_flag) {
            const j = try closure_mod.publishReportJson(a, &report);
            if (try eb.writeStdoutChecked(a, j)) |e| return failWith(eb.Exit.failed, e);
        } else {
            var line: std.ArrayList(u8) = .empty;
            try line.print(a, "published {s} closure_id={s} sha256={s}", .{ report.archive, report.closure_id, report.archive_sha256 });
            if (report.sig_path) |sig| try line.print(a, " sig={s}", .{sig});
            if (report.ledger_proof_path) |lp| try line.print(a, " ledger_proof={s}", .{lp});
            try line.append(a, '\n');
            if (try eb.writeStdoutChecked(a, line.items)) |e| return failWith(eb.Exit.failed, e);
        }
        return eb.Exit.ok;
    }

    if (std.mem.eql(u8, sub, "verify")) {
        var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
        var sig: ?[]const u8 = null;
        var allowed_signers: ?[]const u8 = null;
        var ledger_proof: ?[]const u8 = null;
        var ledger_pubkey: ?[]const u8 = null;
        var json_flag = false;
        var archive: ?[]const u8 = null;
        var positional_only = false;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (positional_only) {
                if (archive != null) return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
                archive = arg;
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                positional_only = true;
            } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline closure verify --site FILE [OPTIONS] <ARCHIVE>\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--site")) {
                site_path = takeFlagVal(rest, &i, "--site") orelse return failUsage("--site requires a value");
            } else if (matchFlagName(arg, "--sig")) {
                sig = takeFlagVal(rest, &i, "--sig") orelse return failUsage("--sig requires a value");
            } else if (matchFlagName(arg, "--allowed-signers")) {
                allowed_signers = takeFlagVal(rest, &i, "--allowed-signers") orelse return failUsage("--allowed-signers requires a value");
            } else if (matchFlagName(arg, "--ledger-proof")) {
                ledger_proof = takeFlagVal(rest, &i, "--ledger-proof") orelse return failUsage("--ledger-proof requires a value");
            } else if (matchFlagName(arg, "--ledger-pubkey")) {
                ledger_pubkey = takeFlagVal(rest, &i, "--ledger-pubkey") orelse return failUsage("--ledger-pubkey requires a value");
            } else if (std.mem.eql(u8, arg, "--json")) {
                json_flag = true;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            } else {
                if (archive != null) return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
                archive = arg;
            }
        }

        const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
        const arc = archive orelse return failUsage("the following required arguments were not provided:\n  <ARCHIVE>");

        const s = switch (try loadValidSite(a, sp, null, env_map)) {
            .ok => |st| st,
            .err => |e| return failWith(e.code, e.msg),
        };
        const out = switch (try closure_mod.verify(a, &.{
            .site = &s,
            .archive = arc,
            .sig = sig,
            .allowed_signers = allowed_signers,
            .ledger_proof = ledger_proof,
            .ledger_pubkey = ledger_pubkey,
            .json = json_flag,
        }, env_map, envp)) {
            .ok => |v| v,
            .err => |f| return failWith(f.code, f.msg),
        };
        if (try eb.writeStdoutChecked(a, out)) |e| return failWith(eb.Exit.failed, e);
        return eb.Exit.ok;
    }

    return failUsage(try std.fmt.allocPrint(a, "unrecognized closure subcommand '{s}'", .{sub}));
}

// ---------- Subcommand: completions (hidden) ----------

fn cmdCompletions(a: Allocator, args: []const []const u8) !u8 {
    var shell_raw: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline completions --shell bash|zsh|fish --out-dir DIR\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--shell")) {
            shell_raw = takeFlagVal(args, &i, "--shell") orelse return failUsage("--shell requires a value");
        } else if (matchFlagName(arg, "--out-dir")) {
            out_dir = takeFlagVal(args, &i, "--out-dir") orelse return failUsage("--out-dir requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }
    const sr = shell_raw orelse return failUsage("--shell is required");
    const od = out_dir orelse return failUsage("--out-dir is required");
    const shell = completions_mod.Shell.parse(sr) orelse return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --shell", .{sr}));
    if (try completions_mod.writeCompletions(a, shell, od)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: man (hidden) ----------

fn cmdMan(a: Allocator, args: []const []const u8) !u8 {
    var out_dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline man --out-dir DIR\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--out-dir")) {
            out_dir = takeFlagVal(args, &i, "--out-dir") orelse return failUsage("--out-dir requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }
    const od = out_dir orelse return failUsage("--out-dir is required");
    if (try completions_mod.writeMan(a, od)) |e| return failWith(eb.Exit.failed, e);
    return eb.Exit.ok;
}

// ---------- Subcommand: run-batch (hidden internal allocation runner) ----------

fn cmdRunBatch(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var spec_path: ?[]const u8 = null;
    var report_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (matchFlagName(arg, "--spec")) {
            spec_path = takeFlagVal(args, &i, "--spec") orelse return failUsage("--spec requires a value");
        } else if (matchFlagName(arg, "--report")) {
            report_path = takeFlagVal(args, &i, "--report") orelse return failUsage("--report requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }
    const sp = spec_path orelse return failUsage("--spec is required");
    const rp = report_path orelse return failUsage("--report is required");
    return switch (try batch_mod.execute(a, sp, rp, env_map)) {
        .ok => |c| c,
        .err => |e| failWith(e.code, e.msg),
    };
}

test "import all Phase 4A/4B modules for unit test discovery" {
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
    _ = metrics_mod;
    _ = notify_mod;
    _ = sbom_mod;
    _ = staging_mod;
    _ = resume_mod;
    _ = offline_mod;
    _ = batch_mod;
    _ = summary_mod;
    _ = attest_mod;
    _ = audit_mod;
    _ = closure_mod;
    _ = completions_mod;
    _ = run_mod;
    _ = watch_mod;
    _ = @import("lint.zig");
    _ = @import("select.zig");
    _ = @import("eessi.zig");
}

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
const fill_mod = @import("fill.zig");
const summary_mod = @import("summary.zig");
const attest_mod = @import("attest.zig");
const audit_mod = @import("audit.zig");
const closure_mod = @import("closure.zig");
const completions_mod = @import("completions.zig");
const run_mod = @import("run.zig");
const locked_mod = @import("locked.zig");
const env_diff_mod = @import("env_diff.zig");
const approval_mod = @import("site_approval.zig");
const elf_check = @import("elf_check.zig");
const watch_mod = @import("watch.zig");
const eessi_mod = @import("eessi.zig");
const anchor_mod = @import("anchor.zig");
const built_source_mod = @import("built_source.zig");
const checkout_mod = @import("checkout.zig");
const easyblocks_pins_mod = @import("easyblocks_pins.zig");
const exec_mod = @import("exec.zig");
const force_flags_mod = @import("force_flags.zig");
const guest_mod = @import("guest.zig");
const install_mod = @import("install.zig");
const kvm_mod = @import("kvm.zig");
const licence_mod = @import("licence.zig");
const receipt_mod = @import("receipt.zig");
const staged_prepare_mod = @import("staged_prepare.zig");

const Allocator = std.mem.Allocator;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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
    \\  install  Install the release binaries the site file pins, or verify them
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
    if (linux.getpid() == 1) {
        guest_mod.pid1();
    }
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
    if (std.mem.eql(u8, sub, "__worker-status")) {
        if (rest.len < 2 or !std.mem.eql(u8, rest[0], "--")) return eb.Exit.usage;
        @import("worker_status.zig").announce(a, env_map);
        return native_exec.execDirect(a, rest[1..], null, env_map, envp);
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
    if (std.mem.eql(u8, sub, "__elf-check")) {
        return elf_check.run(a, rest, env_map);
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
        const help_args = try a.alloc([]const u8, rest.len);
        @memcpy(help_args[0 .. rest.len - 1], rest[1..]);
        help_args[rest.len - 1] = "--help";
        return dispatchSubcommand(a, rest[0], help_args, env_map, envp);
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
    if (std.mem.eql(u8, sub, "install")) return cmdInstall(a, rest, env_map);
    if (std.mem.eql(u8, sub, "status")) return cmdStatus(a, rest, env_map);
    if (std.mem.eql(u8, sub, "metrics")) return cmdMetrics(a, rest, env_map);
    if (std.mem.eql(u8, sub, "completions")) return cmdCompletions(a, rest);
    if (std.mem.eql(u8, sub, "anchor-hold")) {
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                if (try eb.writeStdoutChecked(a, "Usage: eb-pipeline anchor-hold\n")) |e| return failWith(eb.Exit.failed, e);
                return eb.Exit.ok;
            }
        }
        return anchor_mod.waitForever();
    }
    if (std.mem.eql(u8, sub, "man")) return cmdMan(a, rest);
    if (std.mem.eql(u8, sub, "exec")) return cmdExec(a, rest, env_map, envp);
    if (std.mem.eql(u8, sub, "run-batch")) return cmdRunBatch(a, rest, env_map);
    if (std.mem.eql(u8, sub, "run-fill")) return cmdRunFill(a, rest, env_map);

    eb.logPrint("error: unrecognized subcommand '{s}'", .{sub});
    return eb.Exit.usage;
}

// ---------- CLI Parsing Helpers ----------

fn failUsage(msg: []const u8) u8 {
    eb.logPrint("ERROR [main] -: {s}", .{msg});
    return eb.Exit.usage;
}

fn stopsCheck(code: u8) bool {
    return code == eb.Exit.usage or code == eb.Exit.sigint or code == eb.Exit.sigterm;
}

fn dominate(cur: u8, next: u8) u8 {
    if (stopsCheck(cur)) return cur;
    if (stopsCheck(next)) return next;
    if (cur == eb.Exit.failed or next == eb.Exit.failed) return eb.Exit.failed;
    if (cur == eb.Exit.refused or next == eb.Exit.refused) return eb.Exit.refused;
    if (cur == eb.Exit.pending or next == eb.Exit.pending) return eb.Exit.pending;
    return if (cur != eb.Exit.ok) cur else next;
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
    if (std.mem.eql(u8, opt_name, "--run-id") and !isRunIdName(v)) return opt_name;
    return null;
}

/// A run id names one directory under the shard and log roots: 1 to 128 of
/// letters, digits, `.`, `_`, `-`, `+`, `:` and `@`, starting with a letter
/// or a digit. A `/` or a leading `.` would name a directory elsewhere.
fn isRunIdName(v: []const u8) bool {
    if (v.len == 0 or v.len > 128) return false;
    if (!std.ascii.isAlphanumeric(v[0])) return false;
    for (v) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        switch (c) {
            '.', '_', '-', '+', ':', '@' => {},
            else => return false,
        }
    }
    return true;
}

test "a run id is one directory name" {
    const t = std.testing;
    try t.expect(validateOptionValue("--run-id", "20261223_101500") == null);
    try t.expect(validateOptionValue("--run-id", "pr-1234.rome+gpu") == null);
    try t.expect(validateOptionValue("--run-id", "../../tmp/evil") != null);
    try t.expect(validateOptionValue("--run-id", "/tmp/evil") != null);
    try t.expect(validateOptionValue("--run-id", "a/b") != null);
    try t.expect(validateOptionValue("--run-id", "..") != null);
    try t.expect(validateOptionValue("--run-id", ".hidden") != null);
    try t.expect(validateOptionValue("--run-id", "-x") != null);
    try t.expect(validateOptionValue("--run-id", "a b") != null);
    try t.expect(validateOptionValue("--log-stamp", "a/b") == null);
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

const LoadSiteResult = union(enum) {
    ok: schema.Site,
    err: struct { code: u8, msg: []const u8 },
};

fn loadValidSite(a: Allocator, path: []const u8, lists_dir: ?[]const u8, env_map: zc.env.Env) !LoadSiteResult {
    return loadValidSiteFor(a, path, lists_dir, null, env_map);
}

/// Parse `pinned`, the approved bytes of the site file, when it is set.
/// Otherwise read `path`.
fn loadSiteText(a: Allocator, path: []const u8, pinned: ?[]const u8, build_type: ?[]const u8, env_map: zc.env.Env) !site_mod.ParseResult {
    if (pinned) |text| return site_mod.loadText(a, text, env_map, build_type);
    return site_mod.loadFor(a, path, env_map, build_type);
}

const ApprovedSite = union(enum) {
    ok: []const u8,
    err: struct { code: u8, msg: []const u8 },
};

/// Read the site file once and return its bytes when the approval list at
/// `list` names their SHA-256.
fn approveSite(a: Allocator, list: []const u8, path: []const u8) !ApprovedSite {
    const shown_list = try eb.displayLossy(a, list);
    const text = eb.readRegularFile(a, list, approval_mod.max_list_bytes) catch |err| {
        const detail = switch (err) {
            error.StreamTooLong => "file exceeds size limit",
            error.OutOfMemory => return error.OutOfMemory,
            else => |se| try eb.formatOsError(a, se),
        };
        return .{ .err = .{ .code = eb.Exit.usage, .msg = try std.fmt.allocPrint(a, "cannot read --site-approvals {s}: {s}", .{ shown_list, detail }) } };
    };
    const approved = switch (try approval_mod.parse(a, text)) {
        .ok => |d| d,
        .bad_line => |n| return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try std.fmt.allocPrint(a, "--site-approvals {s}: line {d} is not a lowercase SHA-256 digest, alone or followed by two spaces or \" *\" and a label", .{ shown_list, n }),
        } },
    };
    const bytes = switch (try site_mod.readText(a, path)) {
        .ok => |t| t,
        .err => |m| return .{ .err = .{ .code = eb.Exit.usage, .msg = m } },
    };
    switch (approval_mod.check(approved, bytes)) {
        .approved => |same| return .{ .ok = same },
        .refused => |d| return .{ .err = .{
            .code = eb.Exit.refused,
            .msg = try std.fmt.allocPrint(a, "site file {s} is not approved: SHA-256 {s} is not in {s}", .{ try eb.displayLossy(a, path), &d, shown_list }),
        } },
    }
}

fn loadValidSiteFor(a: Allocator, path: []const u8, lists_dir: ?[]const u8, build_type: ?[]const u8, env_map: zc.env.Env) !LoadSiteResult {
    return loadValidSiteText(a, path, null, lists_dir, build_type, env_map);
}

fn loadValidSiteText(a: Allocator, path: []const u8, pinned: ?[]const u8, lists_dir: ?[]const u8, build_type: ?[]const u8, env_map: zc.env.Env) !LoadSiteResult {
    const s = switch (try loadSiteText(a, path, pinned, build_type, env_map)) {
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
        return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    }
    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const s = switch (try loadValidSiteFor(a, sp, null, build_type, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const sf = try siteFileCanonical(a, sp);
    const self_bin = try eb.selfExeOrDefault(a);
    const res = switch (fmt) {
        .json => try resolve.explainJson(a, &s, sf, target, build_type, self_bin),
        .toml => try resolve.explainToml(a, &s, sf, target, build_type, self_bin),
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

fn licenceConfigFromSchema(a: Allocator, l: *const schema.Licences) !licence_mod.Config {
    var licensed: std.ArrayList([]const u8) = .empty;
    for (l.groups.entries) |e| try licensed.append(a, e.key);
    if (l.required) |r| {
        for (r.software) |sw| try licensed.append(a, sw);
    }
    var groups: std.StringHashMapUnmanaged(licence_mod.Group) = .empty;
    for (l.groups.entries) |e| {
        try groups.put(a, e.key, .{
            .name = e.value,
            .gid = l.gids.get(e.value) orelse 0,
        });
    }
    var below: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (l.below_version.entries) |e| {
        try below.put(a, e.key, e.value);
    }
    return .{
        .licensed = try licensed.toOwnedSlice(a),
        .groups = groups,
        .below = below,
    };
}

fn checkBuiltSources(a: Allocator, s: *const schema.Site, write: bool, envp: zc.proc.Envp) !u8 {
    const name = s.site.name;
    const repo = s.filesystems.configs_repo orelse
        return failUsage("--built-sources: filesystems.configs_repo names no recipe repository");
    if (s.built_sources.len == 0) {
        return failUsage("--built-sources: the site file has no [[built_sources]]");
    }
    var code: u8 = eb.Exit.ok;
    for (s.built_sources) |*b| {
        switch (try built_source_mod.run(a, b, repo, write, envp)) {
            .ok => |o| {
                for (o.notes) |n| eb.logPrint("INFO [built-sources] {s}: {s}", .{ name, n });
                for (o.problems) |p| eb.logPrint("ERROR [built-sources] {s}: {s}", .{ name, p });
                if (o.problems.len == 0) {
                    eb.logPrint("INFO [built-sources] {s}: {s}: HEAD's {s} archives to {s}", .{ name, b.tarball, b.tree, o.digest });
                } else {
                    code = eb.Exit.failed;
                }
            },
            .err => |msg| {
                return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "built source {s}: {s}", .{ b.tarball, msg }));
            },
        }
    }
    return code;
}

fn checkLicenceRecipes(a: Allocator, s: *const schema.Site) !u8 {
    const name = s.site.name;
    const l = if (s.licences) |*lic| (if (lic.enabled) lic else null) else null;
    const lic = l orelse return failUsage("--licences: the site file has no enabled [licences] table");
    const repo = s.filesystems.configs_repo orelse
        return failUsage("--licences: filesystems.configs_repo names no recipe repository");
    const cfg = try licenceConfigFromSchema(a, lic);
    const r = licence_mod.checkRecipes(a, &cfg, lic.exempt, repo) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return failWith(eb.Exit.failed, try std.fmt.allocPrint(a, "--licences: cannot read {s}: {s}", .{ repo, detail }));
    };
    for (r.notes) |n| eb.logPrint("INFO [licences] {s}: {s}", .{ name, n });
    for (r.problems) |p| eb.logPrint("ERROR [licences] {s}: {s}", .{ name, p });
    if (r.problems.len > 0) {
        eb.logPrint(
            "ERROR [licences] {s}: {d} licence-enforcement problem(s): below its threshold a licensed installation needs a group, at or above it the key check, and nothing may have neither",
            .{ name, r.problems.len },
        );
        return eb.Exit.failed;
    }
    eb.logPrint(
        "INFO [licences] {s}: {d} group-managed and {d} self-enforcing easyconfigs, all covered",
        .{ name, r.restricted, r.exempt },
    );
    return eb.Exit.ok;
}

fn checkLicenceInstalled(a: Allocator, s: *const schema.Site, raw_roots: []const []const u8) !u8 {
    const name = s.site.name;
    const l = if (s.licences) |*lic| (if (lic.enabled) lic else null) else null;
    const lic = l orelse return failUsage("--installed: the site file has no enabled [licences] table");
    var roots: std.ArrayList([]const u8) = .empty;
    if (raw_roots.len == 0) {
        for (lic.audit_roots) |pat| {
            const expanded = try licence_mod.expandRoot(a, pat);
            for (expanded) |ep| try roots.append(a, ep);
        }
    } else {
        for (raw_roots) |rt| try roots.append(a, rt);
    }
    if (roots.items.len == 0) {
        return failUsage("--installed: no software tree named, and licences.audit_roots matches none");
    }
    for (lic.groups.entries) |e| {
        if (!lic.gids.containsKey(e.value)) {
            return failUsage(try std.fmt.allocPrint(
                a,
                "--installed: licences.gids has no id for group `{s}` of `{s}`; the check compares numeric group ids and reads no group database",
                .{ e.value, e.key },
            ));
        }
    }
    var evidence: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (lic.evidence.entries) |e| try evidence.put(a, e.key, e.value);
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    for (lic.gids.entries) |e| try names.put(a, e.value, e.key);
    const cfg = try licenceConfigFromSchema(a, lic);
    const r = try licence_mod.checkInstalled(a, &cfg, &evidence, &names, roots.items);
    for (r.ok) |o| eb.logPrint("INFO [licences] {s}: ok {s}", .{ name, o });
    for (r.notes) |n| eb.logPrint("INFO [licences] {s}: {s}", .{ name, n });
    for (r.problems) |p| eb.logPrint("ERROR [licences] {s}: {s}", .{ name, p });
    if (r.problems.len > 0) {
        eb.logPrint(
            "ERROR [licences] {s}: {d} problem(s) across {d} installation(s) of licensed software: fix a group problem with chgrp -R and chmod -R o-rwx as the tree's owner, a logs problem with chmod -R o-rwx; never restrict an exempt installation reported as enforcing its own licence",
            .{ name, r.problems.len, r.checked },
        );
        return eb.Exit.failed;
    }
    eb.logPrint(
        "INFO [licences] {s}: {d} installation(s) of licensed software, all as configured",
        .{ name, r.checked },
    );
    return eb.Exit.ok;
}

const CheckArgs = struct {
    site_path: ?[]const u8 = null,
    site_bytes: ?[]const u8 = null,
    lists_dir: ?[]const u8 = null,
    probe_tools: bool = false,
    list_path: ?[]const u8 = null,
    target: ?[]const u8 = null,
    checks: []const stack_checks.StackCheck = &.{},
    check_from_commit: bool = false,
    fc_opts: from_commit.Options = .{},
    gap_args: gap.GapArgs = .{},
    licences: bool = false,
    installed: ?[]const []const u8 = null,
    built_sources: ?bool = null,
};

fn runCheck(a: Allocator, ca: CheckArgs, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var loaded_site: ?schema.Site = null;
    if (ca.site_path) |sp| {
        const s = switch (try loadValidSiteText(a, sp, ca.site_bytes, ca.lists_dir, null, env_map)) {
            .ok => |st| st,
            .err => |e| return failWith(e.code, e.msg),
        };
        // Each build type is the file as its runs read it.
        for (s.build_types.entries) |ent| {
            switch (try loadValidSiteText(a, sp, ca.site_bytes, ca.lists_dir, ent.key, env_map)) {
                .ok => {},
                .err => |e| return failWith(e.code, e.msg),
            }
        }
        loaded_site = s;
    } else if (!ca.check_from_commit or ca.checks.len > 0) {
        return failUsage("pass --site or --check-from-commit with --list");
    }

    var code: u8 = eb.Exit.ok;
    if (loaded_site) |*s| {
        if (s.modules.init.len > 0 and s.modules.unuse_path and !std.mem.startsWith(u8, s.modules.init[0], "/")) {
            eb.logPrint(
                "WARN [check] {s}: modules.unuse_path clears MODULEPATH before the purge, so `{s}` has no path to load from; load it by absolute path or drop unuse_path",
                .{ s.site.name, s.modules.init[0] },
            );
        }
        if (s.admissionOn()) |adm| {
            if (adm.required and (!adm.observesQuota() or adm.reservations == null)) {
                eb.logPrint("WARN [check] {s}: admission.required is set without a quota source (quota_gpfs or quota_json) and reservations; `run` will refuse with exit 78", .{s.site.name});
            }
            if (adm.live_jobs_user == null and adm.observesQuota() and adm.reservations != null) {
                eb.logPrint("WARN [check] {s}: admission.live_jobs_user is unset; stack admit then counts every other job's reservation, including those of jobs that ended without removing theirs", .{s.site.name});
            }
        }
        if (ca.probe_tools) {
            const probs = try host.localProblems(a, s, env_map);
            for (probs) |p| eb.logPrint("WARN [check] {s}: {s}", .{ s.site.name, p });
            if (try host.ebProblem(a, s, env_map, envp)) |p| eb.logPrint("WARN [check] {s}: {s}", .{ s.site.name, p });
            if (try tools.checkVersions(a, s, true, env_map, envp)) |prob| {
                return failUsage(prob);
            }
        }
        if (ca.checks.len > 0) {
            if (try stack_checks.run(a, s, ca.list_path.?, ca.target, ca.checks, env_map, envp)) |err| {
                return failWith(err.code, err.msg);
            }
        }
        if (try gap.run(a, s, ca.gap_args, env_map, envp)) |err| {
            return failWith(err.code, err.msg);
        }
        eb.logPrint("INFO [check] {s}: site file is valid", .{s.site.name});
        if (ca.licences) {
            const c = try checkLicenceRecipes(a, s);
            if (stopsCheck(c)) return c;
            code = dominate(code, c);
        }
        if (stopsCheck(code)) return code;
        if (ca.built_sources) |write| {
            const c = try checkBuiltSources(a, s, write, envp);
            if (stopsCheck(c)) return c;
            code = dominate(code, c);
        }
        if (ca.installed) |roots| {
            const c = try checkLicenceInstalled(a, s, roots);
            if (stopsCheck(c)) return c;
            code = dominate(code, c);
        }
    }

    if (ca.check_from_commit) {
        const s_ptr: ?*const schema.Site = if (loaded_site) |*s| s else null;
        switch (try from_commit.run(a, s_ptr, ca.list_path.?, ca.fc_opts, env_map, envp)) {
            .ok => |fc| code = dominate(code, fc),
            .err => |e| return failWith(e.code, e.msg),
        }
    }
    return code;
}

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
    var licences = false;
    var installed_set = false;
    var installed_roots: std.ArrayList([]const u8) = .empty;
    var built_sources = false;
    var write_built_sources = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline check [OPTIONS]\n\nOptions:\n      --site <SITE>                  Site file [env: EB_PIPELINE_SITE=]\n      --lists-dir <LISTS_DIR>        Directory that must hold every build list a target names\n      --list <LIST>                  Build list or easystack to pass to requested eb-stack checks\n      --target <TARGET>              Limit target-dependent settings to this target\n      --probe-tools                  Check configured helper tool versions\n      --stack-checks <CHECKS>        Comma-separated eb-stack checks\n      --check-from-commit            Verify --from-commit pins via eb-stack\n      --gap-out <DIR>                Write gap analysis report directory\n      --generation <NAME>            Target generation for gap analysis\n      --shadow                       Run shadow gap check\n      --licences                     Check every easyconfig of a licensed package in configs_repo\n      --installed [ROOT]...          Check installed software trees against [licences]\n      --built-sources                Rebuild each [[built_sources]] tarball from HEAD and compare\n      --write-built-sources          Write each [[built_sources]] tarball from HEAD\n  -h, --help                         Print help\n");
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
        } else if (std.mem.eql(u8, arg, "--licences")) {
            licences = true;
        } else if (std.mem.eql(u8, arg, "--installed")) {
            installed_set = true;
            while (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                try installed_roots.append(a, args[i]);
            }
        } else if (std.mem.startsWith(u8, arg, "--installed=")) {
            installed_set = true;
            try installed_roots.append(a, arg["--installed=".len..]);
        } else if (std.mem.eql(u8, arg, "--built-sources")) {
            built_sources = true;
        } else if (std.mem.eql(u8, arg, "--write-built-sources")) {
            write_built_sources = true;
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (target_from_cli and checks.items.len == 0) {
        return failUsage("'--target' requires '--stack-checks <CHECKS>'");
    }
    if (licences and site_path == null) return failUsage("--licences requires --site");
    if (installed_set and site_path == null) return failUsage("--installed requires --site");
    if (built_sources and site_path == null) return failUsage("--built-sources requires --site");
    if (write_built_sources and site_path == null) return failUsage("--write-built-sources requires --site");
    if (built_sources and write_built_sources) return failUsage("--write-built-sources cannot be used with --built-sources");

    if ((fc_opts.easyconfigs_repo != null or fc_opts.easyblocks_repo != null or fc_opts.easybuild_version != null) and !check_from_commit) {
        return failUsage("--easyconfigs-repo, --easyblocks-repo, and --easybuild-version require --check-from-commit");
    }
    if (check_from_commit and list_path == null) return failUsage("--check-from-commit requires --list");
    if (checks.items.len > 0 and list_path == null) return failUsage("--stack-checks requires --list");
    if (gap_args.gap_out != null and gap_args.generation == null) return failUsage("--gap-out requires --generation");
    if (gap_args.generation != null and gap_args.gap_out == null) return failUsage("--generation requires --gap-out");
    if (gap_args.shadow and gap_args.gap_out == null) return failUsage("--shadow requires --gap-out");

    if (validateOptionValue("--generation", gap_args.generation)) |opt| {
        return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    }
    if (check_from_commit) {
        if (validateOptionValue("--easybuild-version", fc_opts.easybuild_version)) |opt| {
            return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
        }
    }

    return runCheck(a, .{
        .site_path = site_path,
        .lists_dir = lists_dir,
        .probe_tools = probe_tools,
        .list_path = list_path,
        .target = target,
        .checks = checks.items,
        .check_from_commit = check_from_commit,
        .fc_opts = fc_opts,
        .gap_args = gap_args,
        .licences = licences,
        .installed = if (installed_set) installed_roots.items else null,
        .built_sources = if (built_sources or write_built_sources) write_built_sources else null,
    }, env_map, envp);
}

// ---------- Shared Plan/Run Helpers ----------

const FileIdentity = struct {
    dev: u64,
    ino: u64,
    mtime_sec: i64,
    mtime_nsec: i64,

    fn eql(a_id: FileIdentity, b_id: FileIdentity) bool {
        return a_id.dev == b_id.dev and a_id.ino == b_id.ino and
            a_id.mtime_sec == b_id.mtime_sec and a_id.mtime_nsec == b_id.mtime_nsec;
    }
};

fn fileIdentity(path: []const u8) ?FileIdentity {
    const st = zc.fsx.statAt(zc.fsx.cwd, path, true) catch return null;
    return .{
        .dev = st.dev,
        .ino = st.ino,
        .mtime_sec = st.mtime.sec,
        .mtime_nsec = st.mtime.nsec,
    };
}

fn appendSummary(a: Allocator, result_path: []const u8, summary_path: []const u8) void {
    const text = eb.readTextFile(a, result_path, 32 * 1024 * 1024) catch return;
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch |err| {
        eb.logPrint("WARN [run] -: cannot read {s}: {s}", .{ result_path, @errorName(err) });
        return;
    };
    var rows: std.ArrayList(u8) = .empty;
    if (parsed.value == .object) {
        if (parsed.value.object.get("lines")) |lv| {
            if (lv == .array) {
                for (lv.array.items) |l| {
                    if (l != .object) continue;
                    const ec = if (l.object.get("easyconfig")) |v| (if (v == .string) v.string else "?") else "?";
                    const st_raw = if (l.object.get("status")) |v| (if (v == .string) v.string else "unknown") else "unknown";
                    const note_opt: ?[]const u8 = if (l.object.get("note")) |v| (if (v == .string) v.string else null) else null;
                    const word = std.ascii.allocUpperString(a, st_raw) catch return;
                    rows.appendSlice(a, ec) catch return;
                    if (ec.len < 60) {
                        var pad: usize = 60 - ec.len;
                        while (pad > 0) : (pad -= 1) rows.append(a, ' ') catch return;
                    }
                    rows.append(a, ' ') catch return;
                    rows.appendSlice(a, word) catch return;
                    if (note_opt) |n| {
                        rows.appendSlice(a, ": ") catch return;
                        rows.appendSlice(a, n) catch return;
                    }
                    rows.append(a, '\n') catch return;
                }
            }
        }
    }
    const fd = zc.sys.openat(zc.fsx.cwd, summary_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
    }, 0o666) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| eb.formatOsError(a, se) catch @errorName(err) else @errorName(err);
        eb.logPrint("WARN [run] -: cannot write {s}: {s}", .{ summary_path, detail });
        return;
    };
    defer zc.sys.close(fd);
    zc.sys.writeAll(fd, rows.items) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| eb.formatOsError(a, se) catch @errorName(err) else @errorName(err);
        eb.logPrint("WARN [run] -: cannot write {s}: {s}", .{ summary_path, detail });
    };
}

fn refuseStrays(a: Allocator, s: *const schema.Site, build_type: []const u8, lines: []const list_mod.ListLine) !?[]const u8 {
    const bt = s.build_types.get(build_type) orelse return null;
    var bad: usize = 0;
    for (lines) |l| {
        const file = if (std.mem.lastIndexOfScalar(u8, l.easyconfig, '/')) |idx| l.easyconfig[idx + 1 ..] else l.easyconfig;
        var found_opt: ?[]const u8 = null;
        for (l.args) |arg| {
            const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
            if (name.len > 1 and name[0] == '-') {
                for (bt.refuse_options) |pat| {
                    if (exec_mod.fnmatch(pat, name)) {
                        found_opt = name;
                        break;
                    }
                }
            }
            if (found_opt != null) break;
        }
        var why_buf: ?[]const u8 = null;
        if (found_opt) |o| {
            why_buf = try std.fmt.allocPrint(a, "carries {s}", .{o});
        } else {
            for (bt.refuse_easyconfigs) |pat| {
                if (exec_mod.fnmatch(pat, file)) {
                    why_buf = try std.fmt.allocPrint(a, "builds {s}", .{file});
                    break;
                }
            }
        }
        if (why_buf) |why| {
            eb.logPrint("ERROR [run] -: a {s} build refuses this line, which {s}: {s}", .{ build_type, why, l.raw });
            bad += 1;
        }
    }
    if (bad == 0) return null;
    return try std.fmt.allocPrint(
        a,
        "{d} line(s) of the list are not built in a {s} build: build_types.{s} refuses them",
        .{ bad, build_type, build_type },
    );
}

fn forceLines(
    a: Allocator,
    lines_in: []const list_mod.ListLine,
    force: []const []const u8,
) !union(enum) {
    ok: struct { lines: []list_mod.ListLine, changed: bool },
    err: []const u8,
} {
    for (force) |f| {
        var ok = f.len > 3 and std.mem.endsWith(u8, f, ".eb");
        if (ok) {
            for (f) |b| {
                if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '.' or b == '+' or b == '-')) {
                    ok = false;
                    break;
                }
            }
        }
        if (!ok) {
            const shown = f[0..@min(f.len, 80)];
            return .{ .err = try std.fmt.allocPrint(a, "--force `{s}` is not an easyconfig file name", .{shown}) };
        }
    }
    for (force) |f| {
        var hits: usize = 0;
        for (lines_in) |l| {
            const base = if (std.mem.lastIndexOfScalar(u8, l.easyconfig, '/')) |i| l.easyconfig[i + 1 ..] else l.easyconfig;
            if (std.mem.eql(u8, base, f)) hits += 1;
        }
        if (hits != 1) {
            return .{ .err = try std.fmt.allocPrint(a, "--force `{s}` matches {d} lines", .{ f, hits }) };
        }
    }
    const out = try a.alloc(list_mod.ListLine, lines_in.len);
    var any = false;
    for (lines_in, 0..) |l, idx| {
        var copy = l;
        const base = if (std.mem.lastIndexOfScalar(u8, l.easyconfig, '/')) |i| l.easyconfig[i + 1 ..] else l.easyconfig;
        var matched = false;
        for (force) |f| {
            if (std.mem.eql(u8, base, f)) {
                matched = true;
                break;
            }
        }
        if (matched) {
            const new_args = try a.alloc([]u8, l.args.len + 1);
            @memcpy(new_args[0..l.args.len], l.args);
            new_args[l.args.len] = try a.dupe(u8, "-f");
            copy.args = new_args;
            copy.raw = try std.fmt.allocPrint(a, "{s} -f", .{l.raw});
            eb.logPrint("INFO [run] -: forced: {s}", .{copy.raw});
            any = true;
        }
        out[idx] = copy;
    }
    return .{ .ok = .{ .lines = out, .changed = any } };
}

fn nameTheEnvironment(a: Allocator, site_name: []const u8, keep: []const []const u8, set_map: schema.StringMap) !void {
    const cur = zc.env.Env.fromEnvp(@ptrCast(std.c.environ));
    var removed: std.ArrayList([]const u8) = .empty;
    for (cur.entries) |entry_z| {
        const entry = std.mem.span(entry_z);
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        var keep_it = false;
        for (keep) |n| {
            if (std.mem.eql(u8, key, n)) {
                keep_it = true;
                break;
            }
        }
        if (!keep_it) {
            try removed.append(a, try a.dupe(u8, key));
        }
    }
    for (removed.items) |k| {
        const kz = try a.dupeSentinel(u8, k, 0);
        if (unsetenv(kz.ptr) != 0) return error.EnvironmentUpdateFailed;
    }
    for (set_map.entries) |e| {
        const kz = try a.dupeSentinel(u8, e.key, 0);
        const vz = try a.dupeSentinel(u8, e.value, 0);
        if (setenv(kz.ptr, vz.ptr, 1) != 0) return error.EnvironmentUpdateFailed;
    }
    const after = zc.env.Env.fromEnvp(@ptrCast(std.c.environ));
    var kept_count: usize = 0;
    for (keep) |n| {
        if (after.get(n) != null) kept_count += 1;
    }
    eb.logPrint(
        "INFO [run] {s}: environment named by the site file: {d} kept, {d} set, {d} removed",
        .{ site_name, kept_count, set_map.entries.len, removed.items.len },
    );
}

fn runGates(
    a: Allocator,
    site_path: []const u8,
    site_bytes: ?[]const u8,
    verify_install: bool,
    licences: bool,
    built_sources: bool,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !?u8 {
    if (verify_install) {
        const c = try runInstall(a, site_path, site_bytes, true, &.{}, env_map);
        if (c != eb.Exit.ok) {
            eb.logPrint("ERROR [run] -: install --verify exited {d}; the run is refused", .{c});
            return eb.Exit.refused;
        }
    }
    if (!(licences or built_sources)) return null;
    const c = try runCheck(a, .{
        .site_path = site_path,
        .site_bytes = site_bytes,
        .licences = licences,
        .built_sources = if (built_sources) false else null,
    }, env_map, envp);
    if (c != eb.Exit.ok) {
        eb.logPrint("ERROR [run] -: check exited {d}; the run is refused", .{c});
        return eb.Exit.refused;
    }
    return null;
}

// ---------- Subcommand: plan ----------

fn cmdPlan(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var list_path: ?[]const u8 = env_map.get("EB_PIPELINE_LIST");
    var pkg_plan_path: ?[]const u8 = env_map.get("EB_PIPELINE_PACKAGE_PLAN");
    var list_from_cli = false;
    var pkg_from_cli = false;
    var verify_pkg_plan = false;
    var verify_elf = false;
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var run_id: ?[]const u8 = env_map.get("EB_PIPELINE_RUN_ID");
    var log_stamp: ?[]const u8 = env_map.get("EB_PIPELINE_LOG_STAMP");
    var offline_bundle: ?[]const u8 = null;
    var require_offline = false;
    var out_path: ?[]const u8 = null;
    var shard_plan: ?[]const u8 = null;
    var force_list: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline plan [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --list <LIST>              Build list or easystack [env: EB_PIPELINE_LIST=]\n      --package-plan <DIR>       Package plan directory\n      --verify-package-plan      Verify package plan checksums\n      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]\n      --build-type <BUILD_TYPE>  Build type [env: EB_PIPELINE_BUILD_TYPE=]\n      --run-id <RUN_ID>          Run identifier [env: EB_PIPELINE_RUN_ID=]\n      --log-stamp <LOG_STAMP>    Log directory stamp [env: EB_PIPELINE_LOG_STAMP=]\n      --out <OUT>                Write plan JSON to FILE\n      --shard-plan <DIR>         Precomputed shard plan directory\n      --offline-bundle <DIR>     Offline bundle directory\n      --require-offline          Refuse to run without an offline bundle\n      --force <EASYCONFIG>       Add -f to lines starting with this easyconfig name\n  -h, --help                     Print help\n");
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
        } else if (std.mem.eql(u8, arg, "--verify-elf")) {
            verify_elf = true;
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
        } else if (matchFlagName(arg, "--force")) {
            const fv = takeFlagVal(args, &i, "--force") orelse return failUsage("--force requires a value");
            try force_list.append(a, fv);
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
    if (verify_elf and pkg_plan_path == null) return failUsage("--verify-elf requires --package-plan");
    if (require_offline and offline_bundle == null) return failUsage("--require-offline requires --offline-bundle");

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    const bt = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");

    if (validateOptionValue("--build-type", bt)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    if (validateOptionValue("--run-id", run_id)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));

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

    var s = switch (try site_mod.loadFor(a, sp, env_map, bt)) {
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

    if (s.list) |*policy| {
        for (lines) |l| {
            if (try plan_mod.writtenRefusal(a, policy, l)) |why| {
                return failWith(eb.Exit.refused, why);
            }
        }
    }
    const forced_res = switch (try forceLines(a, lines, force_list.items)) {
        .ok => |r| r,
        .err => |msg| return failWith(eb.Exit.refused, msg),
    };
    var mut_lines = forced_res.lines;
    var pinned = false;
    if (s.easyblocks_pins) |*conf| {
        switch (try easyblocks_pins_mod.apply(a, conf, mut_lines, envp)) {
            .ok => |r| {
                mut_lines = r.lines;
                pinned = r.changed;
            },
            .err => |msg| return failWith(eb.Exit.refused, try std.fmt.allocPrint(a, "easyblocks pins: {s}", .{msg})),
        }
    }
    lines = mut_lines;
    if (try refuseStrays(a, &s, bt, lines)) |why| {
        return failWith(eb.Exit.refused, why);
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
            .self_bin = try eb.selfExeOrDefault(a),
        },
        .list_path = input_name,
        .forced = forced_res.changed,
        .pinned = pinned,
        .offline_bundle = offline_bundle,
        .offline_wrapper = if (require_offline) sources.?.offline_wrapper else &.{},
        .package_plan_input = pkg_input,
        .verify_package_plan = verify_pkg_plan,
        .verify_elf = verify_elf,
        .elf_root = elf_check.eessiRoot(env_map.get("EESSI_CVMFS_REPO")),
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
    var lines = false;
    var durations = false;
    var compare_stamp: ?[]const u8 = null;
    var json_fmt = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline status [OPTIONS] --site <SITE>\n\nOptions:\n      --site <SITE>      Site file [env: EB_PIPELINE_SITE=]\n      --target <TARGET>  Limit to one target [env: EB_PIPELINE_TARGET=]\n      --last <N>         Show the last N runs [default: 10]\n      --problems-only    Only show runs that were not clean\n      --lines            Under each target, list packages whose status is not success\n      --durations        Under each target, list the duration of each step\n      --compare <STAMP>  Compare package statuses of the newest run with the run named STAMP\n      --format <FORMAT>  Output format: text or json [default: text]\n  -h, --help             Print help\n");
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
        } else if (std.mem.eql(u8, arg, "--lines")) {
            lines = true;
        } else if (std.mem.eql(u8, arg, "--durations")) {
            durations = true;
        } else if (matchFlagName(arg, "--compare")) {
            compare_stamp = takeFlagVal(args, &i, "--compare") orelse return failUsage("--compare requires a value");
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

    if (durations and compare_stamp != null) return failUsage("--durations cannot be used with --compare");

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
    if (compare_stamp) |stamp| {
        if (!eb.isLogStamp(stamp)) {
            return failUsage(try std.fmt.allocPrint(a, "invalid value '{s}' for '--compare <STAMP>'", .{stamp}));
        }
        const compared = switch (try summary_mod.compareRuns(a, root, stamp, target)) {
            .ok => |c| c,
            .err => |e| return failWith(eb.Exit.failed, e),
        };
        const output = if (json_fmt)
            try summary_mod.compareJson(a, root, compared.newest, stamp, compared.rows)
        else
            try summary_mod.compareText(a, compared.newest, stamp, compared.rows);
        if (try eb.writeStdoutChecked(a, output)) |e| return failWith(eb.Exit.failed, e);
        return eb.Exit.ok;
    }
    const runs = switch (try summary_mod.selectedRunsWith(a, root, target, last, problems_only, durations)) {
        .ok => |r| r,
        .err => |e| return failWith(eb.Exit.failed, e),
    };
    if (runs.len == 0) {
        const what: []const u8 = if (problems_only) "no problematic runs under" else "no runs under";
        eb.logPrint("INFO [status] {s}: {s} {s}", .{ target orelse "-", what, root });
    }

    const output = if (json_fmt and durations)
        try summary_mod.statusJsonDurations(a, root, runs, lines)
    else if (json_fmt)
        try summary_mod.statusJsonWith(a, root, runs, lines)
    else if (durations)
        try summary_mod.statusTextDurations(a, runs, lines)
    else
        try summary_mod.statusTextWith(a, runs, lines);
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

fn anchorStop(_: ?*anyopaque) ?i32 {
    const sig = run_mod.interrupted() orelse return null;
    if (sig == @as(i32, @backingInt(linux.SIG.INT))) return eb.Exit.sigint;
    return eb.Exit.sigterm;
}

// ---------- Subcommand: run ----------

fn cmdRun(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var list_path: ?[]const u8 = env_map.get("EB_PIPELINE_LIST");
    var pkg_plan_path: ?[]const u8 = env_map.get("EB_PIPELINE_PACKAGE_PLAN");
    var list_from_cli = false;
    var pkg_from_cli = false;
    var verify_pkg_plan = false;
    var verify_elf = false;
    var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
    var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
    var run_id: ?[]const u8 = env_map.get("EB_PIPELINE_RUN_ID");
    var log_stamp: ?[]const u8 = env_map.get("EB_PIPELINE_LOG_STAMP");
    var offline_bundle: ?[]const u8 = null;
    var require_offline = false;
    var result_path: ?[]const u8 = null;
    var env_diff = false;
    var plan_out: ?[]const u8 = null;
    var metrics_file: ?[]const u8 = null;
    var shard_plan: ?[]const u8 = null;
    var pull = false;
    var static_units = false;
    var dry_run = false;
    var oom_preflight = false;
    var oom_node: ?[]const u8 = null;
    var summary_path: ?[]const u8 = null;
    var resume_result: ?[]const u8 = null;
    var locked_path: ?[]const u8 = null;
    var approvals_path: ?[]const u8 = null;
    var verify_install = false;
    var check_licences = false;
    var check_built_sources = false;
    var force_list: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline run [OPTIONS] --site <SITE> --target <TARGET> --build-type <BUILD_TYPE>\n\nOptions:\n      --site <SITE>              Site file [env: EB_PIPELINE_SITE=]\n      --site-approvals <FILE>    Run only when FILE lists the SHA-256 of the site file; exit 78 and write no output file when it does not\n      --list <LIST>              Build list or easystack [env: EB_PIPELINE_LIST=]\n      --package-plan <DIR>       Package plan directory\n      --verify-package-plan      Verify package plan checksums\n      --target <TARGET>          Target name [env: EB_PIPELINE_TARGET=]\n      --build-type <BUILD_TYPE>  Build type [env: EB_PIPELINE_BUILD_TYPE=]\n      --run-id <RUN_ID>          Run identifier [env: EB_PIPELINE_RUN_ID=]\n      --log-stamp <LOG_STAMP>    Log directory stamp [env: EB_PIPELINE_LOG_STAMP=]\n      --result <FILE>            Write run result JSON to FILE\n      --env-diff                 Record the environment changes of the site and each phase in --result, with secret values withheld\n      --plan-out <FILE>          Write plan JSON to FILE before running\n      --locked <PLAN>            Run only the plan saved in PLAN; exit 78 and write nothing when the plan or input record differs\n      --metrics-file <FILE>      Write Prometheus metrics textfile to FILE\n      --shard-plan <DIR>         Precomputed shard plan directory\n      --pull                     Build the --shard-plan through a node agent that pulls tasks; a plan that cannot be pulled is refused\n      --static                   Build a shard plan as its units; without it a plan with schedule.json is pulled\n      --dry-run                  Print planned commands without executing; with --resume-result, print a resume preview\n      --oom-preflight            Check for known OOM recipes before building\n      --node <SPEC>              Node memory spec for --oom-preflight\n      --summary <FILE>           Append one row per line of the result to FILE\n      --resume-result <FILE>     Resume from a previous run result JSON; with --dry-run, print a resume preview\n      --verify-install           Verify installed binaries before starting\n      --check-licences           Run check --licences before starting\n      --check-built-sources      Run check --built-sources before starting\n      --offline-bundle <DIR>     Offline bundle directory\n      --require-offline          Refuse to run without an offline bundle\n      --force <EASYCONFIG>       Add -f to lines starting with this easyconfig name\n  -h, --help                     Print help\n");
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
        } else if (std.mem.eql(u8, arg, "--verify-elf")) {
            verify_elf = true;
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
        } else if (std.mem.eql(u8, arg, "--env-diff")) {
            env_diff = true;
        } else if (matchFlagName(arg, "--plan-out")) {
            plan_out = takeFlagVal(args, &i, "--plan-out") orelse return failUsage("--plan-out requires a value");
        } else if (matchFlagName(arg, "--locked")) {
            locked_path = takeFlagVal(args, &i, "--locked") orelse return failUsage("--locked requires a value");
        } else if (matchFlagName(arg, "--site-approvals")) {
            const ap = takeFlagVal(args, &i, "--site-approvals") orelse return failUsage("--site-approvals requires a value");
            if (approvals_path != null) return failUsage("--site-approvals is given more than once");
            if (ap.len == 0) return failUsage("--site-approvals must name a file");
            approvals_path = ap;
        } else if (matchFlagName(arg, "--metrics-file")) {
            metrics_file = takeFlagVal(args, &i, "--metrics-file") orelse return failUsage("--metrics-file requires a value");
        } else if (matchFlagName(arg, "--shard-plan")) {
            shard_plan = takeFlagVal(args, &i, "--shard-plan") orelse return failUsage("--shard-plan requires a value");
        } else if (std.mem.eql(u8, arg, "--pull")) {
            pull = true;
        } else if (std.mem.eql(u8, arg, "--static")) {
            static_units = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--oom-preflight")) {
            oom_preflight = true;
        } else if (matchFlagName(arg, "--node")) {
            oom_node = takeFlagVal(args, &i, "--node") orelse return failUsage("--node requires a value");
        } else if (matchFlagName(arg, "--summary")) {
            summary_path = takeFlagVal(args, &i, "--summary") orelse return failUsage("--summary requires a value");
        } else if (matchFlagName(arg, "--resume-result")) {
            resume_result = takeFlagVal(args, &i, "--resume-result") orelse return failUsage("--resume-result requires a value");
        } else if (std.mem.eql(u8, arg, "--verify-install")) {
            verify_install = true;
        } else if (std.mem.eql(u8, arg, "--check-licences")) {
            check_licences = true;
        } else if (std.mem.eql(u8, arg, "--check-built-sources")) {
            check_built_sources = true;
        } else if (matchFlagName(arg, "--force")) {
            const fv = takeFlagVal(args, &i, "--force") orelse return failUsage("--force requires a value");
            try force_list.append(a, fv);
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }

    if (oom_preflight and oom_node == null) return failUsage("--oom-preflight requires --node");
    if (oom_node != null and !oom_preflight) return failUsage("--node requires --oom-preflight");
    if (summary_path != null and result_path == null) return failUsage("--summary requires --result");
    if (env_diff and result_path == null) return failUsage("--env-diff requires --result");
    if (env_diff and dry_run) return failUsage("--env-diff cannot be used with --dry-run");
    if (summary_path) |sum| {
        const sum_inputs = [_]eb.NamedInput{
            .{ .option = "--site", .path = site_path },
            .{ .option = "--list", .path = list_path },
            .{ .option = "--package-plan", .path = pkg_plan_path },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--resume-result", .path = resume_result },
            .{ .option = "--locked", .path = locked_path },
        };
        if (try eb.refuseOutputAlias(a, "--summary", sum, &sum_inputs)) |e| return failUsage(e);
    }

    if (list_from_cli and pkg_from_cli) return failUsage("--list cannot be used with --package-plan");
    if (list_from_cli) pkg_plan_path = null;
    if (pkg_from_cli) list_path = null;
    if (list_path != null and pkg_plan_path != null) return failUsage("--list cannot be used with --package-plan");
    if (list_path == null and pkg_plan_path == null) {
        return failUsage("the following required arguments were not provided:\n  --list <LIST> | --package-plan <PACKAGE_PLAN>");
    }
    if (verify_pkg_plan and pkg_plan_path == null) return failUsage("--verify-package-plan requires --package-plan");
    if (verify_elf and pkg_plan_path == null) return failUsage("--verify-elf requires --package-plan");
    if (require_offline and offline_bundle == null) return failUsage("--require-offline requires --offline-bundle");

    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    const tn = target_name orelse return failUsage("the following required arguments were not provided:\n  --target <TARGET>");
    const bt = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");

    var site_bytes: ?[]const u8 = null;
    if (approvals_path) |ap| {
        const approval_inputs = [_]eb.NamedInput{
            .{ .option = "--site-approvals", .path = ap },
        };
        const outputs = [_]eb.NamedInput{
            .{ .option = "--plan-out", .path = plan_out },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--metrics-file", .path = metrics_file },
            .{ .option = "--summary", .path = summary_path },
        };
        for (outputs) |o| {
            if (try eb.refuseOutputAlias(a, o.option, o.path, &approval_inputs)) |e| return failUsage(e);
        }
        switch (try approveSite(a, ap, sp)) {
            .ok => |bytes| site_bytes = bytes,
            .err => |e| return failWith(e.code, e.msg),
        }
    }

    var saved_plan: ?locked_mod.Saved = null;
    var gates: ?PendingGates = null;
    if (locked_path) |lp| {
        if (std.mem.eql(u8, lp, "-")) return failUsage("--locked must name a file");
        switch (try locked_mod.load(a, lp)) {
            .ok => |sv| saved_plan = sv,
            .err => |f| return failWith(f.code, f.msg),
        }
        gates = .{ .verify_install = verify_install, .licences = check_licences, .built_sources = check_built_sources };
    } else if (try runGates(a, sp, site_bytes, verify_install, check_licences, check_built_sources, env_map, envp)) |refused| {
        return refused;
    }

    const res_before: ?FileIdentity = if (result_path) |rp| fileIdentity(rp) else null;
    const code = try cmdRunInner(
        a,
        sp,
        site_bytes,
        list_path,
        pkg_plan_path,
        verify_pkg_plan,
        verify_elf,
        tn,
        bt,
        run_id,
        log_stamp,
        offline_bundle,
        require_offline,
        result_path,
        env_diff,
        plan_out,
        metrics_file,
        shard_plan,
        pull,
        static_units,
        dry_run,
        oom_node,
        resume_result,
        force_list.items,
        if (saved_plan) |*sv| sv else null,
        gates,
        env_map,
        envp,
    );
    if (summary_path) |sum_p| {
        if (result_path) |rp| {
            const now = fileIdentity(rp);
            const changed = if (now) |n| (if (res_before) |b| !n.eql(b) else true) else false;
            if (changed) appendSummary(a, rp, sum_p);
        }
    }
    return code;
}

/// The gates of `run` that a locked run holds back until its plan matches.
const PendingGates = struct {
    verify_install: bool,
    licences: bool,
    built_sources: bool,
};

fn cmdRunInner(
    a: Allocator,
    sp: []const u8,
    site_bytes: ?[]const u8,
    list_path: ?[]const u8,
    pkg_plan_path: ?[]const u8,
    verify_pkg_plan: bool,
    verify_elf: bool,
    tn: []const u8,
    bt: []const u8,
    run_id: ?[]const u8,
    log_stamp: ?[]const u8,
    offline_bundle: ?[]const u8,
    require_offline: bool,
    result_path: ?[]const u8,
    env_diff: bool,
    plan_out: ?[]const u8,
    metrics_file: ?[]const u8,
    shard_plan: ?[]const u8,
    pull: bool,
    static_units: bool,
    dry_run: bool,
    oom_node: ?[]const u8,
    resume_result: ?[]const u8,
    force_list: []const []const u8,
    saved_plan: ?*const locked_mod.Saved,
    gates: ?PendingGates,
    init_env_map: zc.env.Env,
    init_envp: zc.proc.Envp,
) !u8 {
    var env_map = init_env_map;
    var envp = init_envp;

    if (validateOptionValue("--build-type", bt)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    if (validateOptionValue("--run-id", run_id)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    if (validateOptionValue("--node", oom_node)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));

    if (list_path) |lp| {
        if (!std.unicode.utf8ValidateSlice(lp)) return failUsage("--list path is not valid UTF-8 and cannot be represented in JSON");
    }
    if (pkg_plan_path) |pp| {
        if (!std.unicode.utf8ValidateSlice(pp)) return failUsage("--package-plan path is not valid UTF-8 and cannot be represented in JSON");
    }

    if (plan_out) |po| {
        if (std.mem.eql(u8, po, "-")) return failUsage("--plan-out must name a file");
        const po_inputs = [_]eb.NamedInput{
            .{ .option = "--site", .path = sp },
            .{ .option = "--list", .path = list_path },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--metrics-file", .path = metrics_file },
            .{ .option = "--resume-result", .path = resume_result },
            .{ .option = "--locked", .path = if (saved_plan) |sv| sv.path else null },
        };
        if (try eb.refuseOutputAlias(a, "--plan-out", po, &po_inputs)) |e| return failUsage(e);
    }
    if (metrics_file) |mf| {
        const mf_inputs = [_]eb.NamedInput{
            .{ .option = "--site", .path = sp },
            .{ .option = "--list", .path = list_path },
            .{ .option = "--result", .path = result_path },
            .{ .option = "--resume-result", .path = resume_result },
            .{ .option = "--locked", .path = if (saved_plan) |sv| sv.path else null },
        };
        if (try eb.refuseOutputAlias(a, "--metrics-file", mf, &mf_inputs)) |e| return failUsage(e);
    }
    const source_inputs = [_]eb.NamedInput{
        .{ .option = "--site", .path = sp },
        .{ .option = "--list", .path = list_path },
        .{ .option = "--package-plan", .path = pkg_plan_path },
        .{ .option = "--offline-bundle", .path = offline_bundle },
        .{ .option = "--shard-plan", .path = shard_plan },
        .{ .option = "--locked", .path = if (saved_plan) |sv| sv.path else null },
    };
    // `--resume-result` may name the same file as `--result`: it is read
    // first, then replaced atomically. It stays distinct from `--plan-out`
    // and `--metrics-file`.
    if (try eb.refuseOutputAlias(a, "--result", result_path, &source_inputs)) |e| return failUsage(e);

    if (log_stamp) |st| {
        if (!eb.isLogStamp(st)) {
            return failUsage(try std.fmt.allocPrint(a, "--log-stamp `{s}` is not a UTC time as YYYYMMDD_HHMMSS", .{st}));
        }
    }

    var s = switch (try loadSiteText(a, sp, site_bytes, bt, env_map)) {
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

    const env_before: ?resolve.EnvMap = if (env_diff) try env_diff_mod.snapshot(a, env_map) else null;

    // Before anything starts: apply [environment] refuse/drop/keep/set.
    if (s.environment) |*env_pol| {
        for (env_pol.refuse) |n| {
            if (env_map.get(n)) |v| {
                if (v.len > 0) {
                    return failWith(
                        eb.Exit.refused,
                        try std.fmt.allocPrint(a, "{s} is set, which environment.refuse names: a run does not start with code loaded through the environment", .{n}),
                    );
                }
            }
        }
        var env_mutated = false;
        var drop_secrets: env_diff_mod.Secrets = .{};
        if (env_pol.drop.len > 0) {
            const inherited = env_before orelse try env_diff_mod.snapshot(a, env_map);
            var site_set: resolve.EnvMap = .{};
            try site_set.extendFromStringMap(a, env_pol.set);
            drop_secrets = try env_diff_mod.dropSecrets(a, &inherited, &site_set);
        }
        for (env_pol.drop) |n| {
            if (env_map.get(n)) |v| {
                eb.logPrint("WARN [run] {s}: dropping the inherited {s} ({s})", .{ s.site.name, n, env_diff_mod.droppedValue(&drop_secrets, n, v) });
                const nz = try a.dupeSentinel(u8, n, 0);
                if (unsetenv(nz.ptr) != 0) return failWith(eb.Exit.failed, "a dropped environment variable could not be removed");
                env_mutated = true;
            }
        }
        if (env_pol.keep.len > 0 or env_pol.set.entries.len > 0) {
            nameTheEnvironment(a, s.site.name, env_pol.keep, env_pol.set) catch {
                return failWith(eb.Exit.failed, "the site environment could not be applied");
            };
            env_mutated = true;
        }
        if (env_mutated) {
            envp = @ptrCast(std.c.environ);
            env_map = zc.env.Env.fromEnvp(envp);
        }
    }
    const site_env: ?env_diff_mod.SiteEnv = if (env_before) |b| .{ .before = b, .after = try env_diff_mod.snapshot(a, env_map) } else null;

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

    if (s.list) |*policy| {
        for (lines) |l| {
            if (try plan_mod.writtenRefusal(a, policy, l)) |why| {
                return failWith(eb.Exit.refused, why);
            }
        }
    }
    const forced_res = switch (try forceLines(a, lines, force_list)) {
        .ok => |r| r,
        .err => |msg| return failWith(eb.Exit.refused, msg),
    };
    var mut_lines = forced_res.lines;
    var pinned = false;
    if (s.easyblocks_pins) |*conf| {
        switch (try easyblocks_pins_mod.apply(a, conf, mut_lines, envp)) {
            .ok => |r| {
                mut_lines = r.lines;
                pinned = r.changed;
            },
            .err => |msg| return failWith(eb.Exit.refused, try std.fmt.allocPrint(a, "easyblocks pins: {s}", .{msg})),
        }
    }
    lines = mut_lines;
    if (try refuseStrays(a, &s, bt, lines)) |why| {
        return failWith(eb.Exit.refused, why);
    }

    if (lines.len == 0) {
        return failUsage(try std.fmt.allocPrint(a, "input {s} holds no lines", .{input_name}));
    }

    const locked_id: ?locked_mod.Identity = if (saved_plan != null) locked_mod.identity(run_id, log_stamp, saved_plan, "") else null;
    const eff_stamp = if (locked_id) |id| id.log_stamp else log_stamp orelse try eb.nowUtcStamp(a);
    const eff_run_id = if (locked_id) |id| id.run_id else run_id orelse eff_stamp;
    const self_bin = try eb.selfExeOrDefault(a);

    var planner: plan_mod.Planner = .{
        .scope = .{
            .site = &s,
            .site_file = try siteFileCanonical(a, sp),
            .site_bytes = site_bytes,
            .target = target,
            .build_type = bt,
            .run_id = eff_run_id,
            .log_stamp = eff_stamp,
            .self_bin = self_bin,
            .report_worker = !dry_run,
        },
        .list_path = input_name,
        .forced = forced_res.changed,
        .pinned = pinned,
        .offline_bundle = offline_bundle,
        .offline_wrapper = if (require_offline) sources.?.offline_wrapper else &.{},
        .package_plan_input = pkg_input,
        .verify_package_plan = verify_pkg_plan,
        .verify_elf = verify_elf,
        .elf_root = elf_check.eessiRoot(env_map.get("EESSI_CVMFS_REPO")),
    };
    const resume_preview = dry_run and resume_result != null;
    planner.scope.resume_preview = resume_preview;

    if (!dry_run or resume_preview) {
        if (try tools.checkVersions(a, &s, false, env_map, envp)) |prob| {
            return failUsage(prob);
        }
        if (offline_bundle != null) {
            if (try tools.checkOne(a, &s, .eb_stack, true, env_map, envp)) |prob| {
                return failUsage(prob);
            }
        }
    }

    if (resume_result != null and s.resumeOn() == null) {
        return failUsage("--resume-result needs [resume] enabled = true");
    }
    if (pull and shard_plan == null) return failUsage("--pull needs --shard-plan");
    if (pull and static_units) return failUsage("--pull and --static name the two ways to build a shard plan; give one");
    if (pull and !std.mem.eql(u8, try fill_mod.workerName(a, eff_run_id), eff_run_id)) return failUsage("--pull needs a --run-id of at most 64 letters, digits, '.', '_' and '-'");
    const read_units: ?[]const plan_mod.Unit = if (shard_plan) |spd| switch (try plan_mod.readUnits(a, spd)) {
        .ok => |u| u,
        .err => |f| return failWith(f.code, f.msg),
    } else null;
    const saved_units: ?[]const plan_mod.Unit = if (pull) switch (try pullUnit(a, read_units.?)) {
        .ok => |u| u,
        .err => |msg| return failUsage(msg),
    } else read_units;

    var prior_val: ?resume_mod.Prior = null;
    var resume_refused: ?[]const u8 = null;
    if (saved_plan) |sv| {
        if (resume_result) |rp| {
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
        // A resume that is already refused still has to match the saved plan,
        // or that refusal reaches the admission anchor and writes a result.
        const planned = switch (try plan_mod.buildPlan(a, &planner, lines, saved_units)) {
            .ok => |pl| pl,
            .err => |f| return failWith(f.code, f.msg),
        };
        switch (try locked_mod.check(a, sv, &planner, lines, saved_units, &planned, env_map, envp)) {
            .ok => {},
            .err => |f| return failWith(f.code, f.msg),
        }
        if (gates) |g| {
            if (try runGates(a, sp, site_bytes, g.verify_install, g.licences, g.built_sources, env_map, envp)) |refused| {
                return refused;
            }
        }
    }

    run_mod.installHandlers();

    // The admission anchor lives as long as this function: cancelling it on exit.
    var held_anchor: ?anchor_mod.Anchor = null;
    defer if (held_anchor) |*anc| anc.cancel(envp);
    if (!dry_run) {
        if (s.admissionOn()) |adm| {
            if (adm.anchor.len > 0) {
                const aname = try std.fmt.allocPrint(a, "{s}-{s}-admission", .{ planner.scope.run_id, tn });
                const slurm: anchor_mod.Slurm = .{
                    .sbatch = s.scheduler.sbatch orelse "",
                    .squeue = s.scheduler.squeue orelse "",
                    .scancel = s.scheduler.scancel orelse "",
                };
                eb.logPrint("INFO [admission] {s}: waiting for the inode reservation anchor; this is not a build worker", .{tn});
                switch (try anchor_mod.hold(a, slurm, self_bin, adm.anchor, aname, adm.anchor_wait_seconds, 15, anchorStop, null, envp)) {
                    .ok => |anc| {
                        held_anchor = anc;
                        const kz = try a.dupeSentinel(u8, adm.job_id_env, 0);
                        const vz = try a.dupeSentinel(u8, held_anchor.?.jobId(), 0);
                        if (setenv(kz.ptr, vz.ptr, 1) != 0) return failWith(eb.Exit.failed, "the anchor job id could not be stored");
                        envp = @ptrCast(std.c.environ);
                        env_map = zc.env.Env.fromEnvp(envp);
                        eb.logPrint(
                            "INFO [admission] {s}: anchor job {s} holds the inode reservations of this run",
                            .{ tn, held_anchor.?.jobId() },
                        );
                    },
                    .err => |f| {
                        const code: u8 = if (f.code >= 1 and f.code <= 255) @intCast(f.code) else eb.Exit.failed;
                        return failWith(code, f.msg);
                    },
                }
            }
        }
    }
    const before: ?watch_mod.Listings = if (!dry_run and s.watchOn() != null)
        try watch_mod.listings(a, &planner, lines)
    else
        null;

    if (if (saved_plan == null) resume_result else null) |rp| {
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

    const started_at = try eb.nowUtcRfc3339(a);
    const began = eb.monoNanos();
    var res = try run_mod.run(a, &planner, lines, &.{
        .dry_run = dry_run,
        .shard_units = saved_units,
        .pull_plan = if (pull) shard_plan else null,
        .pull_units = if (pull or static_units) null else &pullUnit,
        .default_pull_dir = if (pull or static_units) null else shard_plan,
        .oom_node = oom_node,
        .resume_prior = if (prior_val) |*pv| pv else null,
        .resume_refused = resume_refused,
        .plan_out = plan_out,
        .locked = saved_plan,
        .site_path = sp,
        .list_path = list_path,
        .env_diff = if (site_env) |*se| se else null,
    }, env_map, envp);

    if (res.message) |m| {
        eb.logPrint("ERROR [run] {s}: {s}", .{ tn, m });
    }
    if (res.lock_refused) return @intCast(@mod(res.exit_code, 256));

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
    var verify_force: std.ArrayList([]const u8) = .empty;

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
        } else if (matchFlagName(arg, "--force")) {
            const fv = takeFlagVal(args, &i, "--force") orelse return failUsage("--force requires a value");
            try verify_force.append(a, fv);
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
    const bt = build_type orelse return failUsage("the following required arguments were not provided:\n  --build-type <BUILD_TYPE>");
    const fp = from_path orelse return failUsage("the following required arguments were not provided:\n  --from <FROM>");

    const s = switch (try loadValidSiteFor(a, sp, null, bt, env_map)) {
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
    if (s.list) |*policy| {
        for (lines) |l| {
            if (try plan_mod.writtenRefusal(a, policy, l)) |why| return failWith(eb.Exit.refused, why);
        }
    }
    switch (try s.targetOrErr(a, tn)) {
        .ok => {},
        .err => return failUsage(try std.fmt.allocPrint(a, "no target {s}", .{tn})),
    }

    const forced_res = switch (try forceLines(a, lines, verify_force.items)) {
        .ok => |r| r,
        .err => |msg| return failWith(eb.Exit.refused, msg),
    };
    var verify_lines = forced_res.lines;
    if (s.easyblocks_pins) |*pins| {
        switch (try easyblocks_pins_mod.apply(a, pins, verify_lines, envp)) {
            .ok => |r| verify_lines = r.lines,
            .err => |msg| return failWith(eb.Exit.refused, try std.fmt.allocPrint(a, "easyblocks pins: {s}", .{msg})),
        }
    }
    if (try refuseStrays(a, &s, bt, verify_lines)) |why| return failWith(eb.Exit.refused, why);

    const req: attest_mod.Request = .{
        .site = &s,
        .attest = conf,
        .site_path = sp,
        .list_path = lp,
        .lines = verify_lines,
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

    if (validateOptionValue("--build-type", bt)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
    if (validateOptionValue("--run-id", run_id)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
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

    const s = switch (try loadValidSiteFor(a, sp, null, bt, env_map)) {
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
        .self_bin = try eb.selfExeOrDefault(a),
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
        if (run_mod.interrupted()) |sig| return if (sig == @as(i32, @backingInt(linux.SIG.INT))) eb.Exit.sigint else eb.Exit.sigterm;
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
            .err => |f| return failWith(eb.Exit.failed, f.msg),
        }
        if (run_mod.interrupted()) |sig| return if (sig == @as(i32, @backingInt(linux.SIG.INT))) eb.Exit.sigint else eb.Exit.sigterm;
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

    if (run_mod.interrupted()) |sig| return if (sig == @as(i32, @backingInt(linux.SIG.INT))) eb.Exit.sigint else eb.Exit.sigterm;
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
                if (res.exit_code == 0 and res.interrupted_by == null) return failWith(eb.Exit.failed, f.msg);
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
    if (res.interrupted_by) |ib| {
        if (std.mem.eql(u8, ib, "SIGINT")) return eb.Exit.sigint;
        if (std.mem.eql(u8, ib, "SIGTERM")) return eb.Exit.sigterm;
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
        if (validateOptionValue("--cve", cve)) |opt| return failUsage(try std.fmt.allocPrint(a, "{s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{opt}));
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

// ---------- Subcommand: install ----------

fn installLogCb(_: ?*anyopaque, msg: []const u8) void {
    eb.logPrint("INFO [install] -: {s}", .{msg});
}

fn runInstall(a: Allocator, site_path: []const u8, site_bytes: ?[]const u8, verify: bool, only: []const []const u8, env_map: zc.env.Env) !u8 {
    const s = switch (try loadValidSiteText(a, site_path, site_bytes, null, null, env_map)) {
        .ok => |st| st,
        .err => |e| return failWith(e.code, e.msg),
    };
    const inst = if (s.install) |*i| i else return failUsage("the site file has no [install] table");
    const sel = switch (try install_mod.selected(a, inst, only)) {
        .ok => |list| list,
        .err => |e| return failUsage(e),
    };
    if (verify) {
        const bad = try install_mod.verify(a, inst, sel);
        for (bad) |b| eb.logPrint("ERROR [install] -: {s}", .{b});
        return if (bad.len == 0) eb.Exit.ok else eb.Exit.failed;
    }
    switch (try install_mod.install(a, inst, sel, .{ .func = installLogCb })) {
        .ok => return eb.Exit.ok,
        .err => |e| return failWith(eb.Exit.failed, e),
    }
}

fn cmdInstall(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
    var verify = false;
    var only: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = try eb.writeStdoutChecked(a, "Install the release binaries the site file pins, or verify them\n\nUsage: eb-pipeline install [OPTIONS] --site <SITE>\n\nOptions:\n      --site <SITE>  Site file [env: EB_PIPELINE_SITE=]\n      --verify       Download and write nothing: exit 0 when every installed program has its pinned SHA-256, 1 otherwise\n      --tool <NAME>  Only this tool of [[install.tools]]; repeat for more\n  -h, --help         Print help\n");
            return eb.Exit.ok;
        } else if (matchFlagName(arg, "--site")) {
            site_path = takeFlagVal(args, &i, "--site") orelse return failUsage("--site requires a value");
        } else if (std.mem.eql(u8, arg, "--verify")) {
            verify = true;
        } else if (matchFlagName(arg, "--tool")) {
            const v = takeFlagVal(args, &i, "--tool") orelse return failUsage("--tool requires a value");
            try only.append(a, v);
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }
    const sp = site_path orelse return failUsage("the following required arguments were not provided:\n  --site <SITE>");
    return runInstall(a, sp, null, verify, only.items, env_map);
}

// ---------- Subcommand: exec (hidden node steps) ----------

fn exitFromI32(code: i32) u8 {
    return @intCast(@mod(code, 256));
}

fn execCache(
    a: Allocator,
    site_path: []const u8,
    target_name: []const u8,
    build_type: ?[]const u8,
    run_id: []const u8,
    out_path: []const u8,
    env_map: zc.env.Env,
    log_stamp: ?[]const u8,
) !u8 {
    if (validateOptionValue("--build-type", build_type)) |opt| {
        eb.logPrint("ERROR [caches] {s}: {s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{ target_name, opt });
        return eb.Exit.usage;
    }
    if (validateOptionValue("--run-id", run_id)) |opt| {
        eb.logPrint("ERROR [caches] {s}: {s} must be non-empty and contain no control characters; a run id is one directory name of letters, digits and . _ - + : @, starting with a letter or digit", .{ target_name, opt });
        return eb.Exit.usage;
    }
    const s = switch (try loadValidSiteFor(a, site_path, null, build_type, env_map)) {
        .ok => |st| st,
        .err => |e| {
            eb.logPrint("ERROR [caches] {s}: {s}", .{ target_name, e.msg });
            return e.code;
        },
    };
    const t = switch (try s.targetOrErr(a, target_name)) {
        .ok => |tgt| tgt,
        .err => |msg| {
            eb.logPrint("ERROR [caches] {s}: {s}", .{ target_name, msg });
            return eb.Exit.usage;
        },
    };
    const scope: resolve.Scope = .{
        .site = &s,
        .site_file = try siteFileCanonical(a, site_path),
        .target = t,
        .build_type = build_type,
        .run_id = run_id,
        .log_stamp = log_stamp orelse try eb.nowUtcStamp(a),
        .self_bin = try eb.selfExeOrDefault(a),
    };
    const planner = plan_mod.Planner.init(scope, "");
    const cmd_opt = switch (try planner.cacheCmd(a)) {
        .ok => |c| c,
        .err => |f| {
            eb.logPrint("ERROR [caches] {s}: {s}", .{ target_name, f.msg });
            return f.code;
        },
    };
    const cmd = cmd_opt orelse {
        eb.logPrint("INFO [caches] {s}: no cache command for this target", .{target_name});
        return eb.Exit.ok;
    };
    eb.logPrint("INFO [caches] {s}: start", .{target_name});
    const env_vars = try planner.scope.env(a);
    const unset_vars = try planner.scope.eessiUnsetEnv(a);
    const code = switch (try run_mod.execLogged(a, &cmd, &env_vars, unset_vars, out_path, env_map)) {
        .ok => |c| c,
        .err => |f| {
            eb.logPrint("ERROR [caches] {s}: {s}", .{ target_name, f.msg });
            return f.code;
        },
    };
    if (code == 0) {
        eb.logPrint("INFO [caches] {s}: ok", .{target_name});
    } else {
        eb.logPrint("ERROR [caches] {s}: cache command exited {d}", .{ target_name, code });
    }
    return exitFromI32(code);
}

fn cmdExec(a: Allocator, args: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    if (args.len == 0) {
        return failUsage("exec: missing subcommand");
    }
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help")) {
        _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec <COMMAND>\n\nCommands:\n  rebuild          A staged rebuild when this node has the line's module file, else plain eb\n  job-dir          Resolve and check the job's directory, then run the command\n  commit-pins      Give a bare easybuild-easyconfigs repository the commits a list's --from-commit lines pin\n  shard-paths      Add the installed module trees and robot paths of this environment to a stack shard command\n  licence-apply    Apply the site's licence permissions to what one line installed\n  cache            Run a target's [caches] command\n  modules          Load the site's modules through Lmod, then run the command\n  log-dir          Create DIR and print its physical path as this node resolves it\n  clear-locks      Remove *.lock entries of $EASYBUILD_INSTALLPATH_SOFTWARE/.locks\n  lock-hook        Print the EasyBuild hook that ties each lock to its eb process\n  clean-trees      Empty $EASYBUILD_INSTALLPATH_MODULES and $EASYBUILD_INSTALLPATH_SOFTWARE\n  kvm              Run one job script in a disposable KVM guest as this user\n  guest-job        Run a guest job spec (JSON)\n  staged-prepare   eb-staged-rebuild's preparation program\n  update-checkout  Move a checkout to its remote branch and set top-level permissions\n  force-flags      Name the lines of LIST that force a reinstall (-f, --force)\n  guest-home       Check the private home the host selected for a guest job\n  receipt          The admission receipt of a guest phase\n  cache-finalize   Run a site's cache finaliser as [caches] finalize describes it\n  env-dump         Write the environment to FILE, NUL-separated\n  capture          Run the command with its standard output in FILE\n");
        return eb.Exit.ok;
    }

    if (std.mem.eql(u8, sub, "lock-hook")) {
        if (rest.len > 0) {
            if (rest.len > 1 or !(std.mem.eql(u8, rest[0], "-h") or std.mem.eql(u8, rest[0], "--help"))) {
                return failUsage("exec lock-hook takes no arguments");
            }
            _ = try eb.writeStdoutChecked(a, "Print the EasyBuild hook that ties each installation lock to its eb process. Save it as a .py file for --hooks, or import it in your own hooks file.\n\nUsage: eb-pipeline exec lock-hook > eb_lock_owner.py\n");
            return eb.Exit.ok;
        }
        _ = try eb.writeStdoutChecked(a, @embedFile("lock_owner_hook"));
        return eb.Exit.ok;
    }

    if (std.mem.eql(u8, sub, "clear-locks")) {
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Remove the `*.lock` entries of $EASYBUILD_INSTALLPATH_SOFTWARE/.locks, the EasyBuild installation locks an earlier run left, unless a build job that may hold them is alive. A lock with the link of `exec lock-hook` stays while its own eb process runs, and no other job keeps it.\n\nUsage: eb-pipeline exec clear-locks [OPTIONS] --squeue <SQUEUE> --job-name <JOB_NAMES>\n\nOptions:\n      --site-prefix <SITE_PREFIX>  Also remove *.lock entries under PREFIX/versions/*/software/linux\n      --squeue <SQUEUE>            Absolute path of Slurm's squeue, asked for this user's live jobs\n      --job-name <JOB_NAMES>       Name of a build job of this target. Repeat for more\n      --require-clear              Exit 75 if a lock might still be held\n  -h, --help                       Print help\n");
                return eb.Exit.ok;
            }
        }
        return exec_mod.dispatch(a, args);
    }

    if (std.mem.eql(u8, sub, "cache")) {
        var site_path: ?[]const u8 = env_map.get("EB_PIPELINE_SITE");
        var target_name: ?[]const u8 = env_map.get("EB_PIPELINE_TARGET");
        var build_type: ?[]const u8 = env_map.get("EB_PIPELINE_BUILD_TYPE");
        var run_id: ?[]const u8 = env_map.get("EB_PIPELINE_RUN_ID");
        const log_stamp: ?[]const u8 = env_map.get("EB_PIPELINE_LOG_STAMP");
        var log_path: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec cache [OPTIONS] --site <SITE> --target <TARGET> --run-id <RUN_ID> --log <LOG>\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--site")) {
                site_path = takeFlagVal(rest, &i, "--site") orelse return failUsage("--site requires a value");
            } else if (matchFlagName(arg, "--target")) {
                target_name = takeFlagVal(rest, &i, "--target") orelse return failUsage("--target requires a value");
            } else if (matchFlagName(arg, "--build-type")) {
                build_type = takeFlagVal(rest, &i, "--build-type") orelse return failUsage("--build-type requires a value");
            } else if (matchFlagName(arg, "--run-id")) {
                run_id = takeFlagVal(rest, &i, "--run-id") orelse return failUsage("--run-id requires a value");
            } else if (matchFlagName(arg, "--log")) {
                log_path = takeFlagVal(rest, &i, "--log") orelse return failUsage("--log requires a value");
            } else {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            }
        }
        const sp = site_path orelse return failUsage("--site is required");
        const tn = target_name orelse return failUsage("--target is required");
        const rid = run_id orelse return failUsage("--run-id is required");
        const lp = log_path orelse return failUsage("--log is required");
        if (log_stamp) |st| {
            if (!eb.isLogStamp(st)) return failUsage(try std.fmt.allocPrint(a, "EB_PIPELINE_LOG_STAMP `{s}` is not a UTC time as YYYYMMDD_HHMMSS", .{st}));
        }
        return execCache(a, sp, tn, build_type, rid, lp, env_map, log_stamp);
    }

    if (std.mem.eql(u8, sub, "licence-apply")) {
        var step_args: licence_mod.StepArgs = .{};
        var has_ec = false;
        var has_status = false;
        var has_log_dir = false;
        var has_stem = false;
        var opts: std.ArrayList([]const u8) = .empty;
        var licensed: std.ArrayList([]const u8) = .empty;
        var groups: std.ArrayList([]const u8) = .empty;
        var below: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec licence-apply --easyconfig <EC> --status <STATUS> --log-dir <DIR> --stem <STEM> [OPTIONS]\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--easyconfig")) {
                step_args.easyconfig = takeFlagVal(rest, &i, "--easyconfig") orelse return failUsage("--easyconfig requires a value");
                has_ec = true;
            } else if (matchFlagName(arg, "--recipe")) {
                step_args.recipe = takeFlagVal(rest, &i, "--recipe") orelse return failUsage("--recipe requires a value");
            } else if (matchFlagName(arg, "--status")) {
                step_args.status = takeFlagVal(rest, &i, "--status") orelse return failUsage("--status requires a value");
                has_status = true;
            } else if (matchFlagName(arg, "--line-option")) {
                const v = takeFlagVal(rest, &i, "--line-option") orelse return failUsage("--line-option requires a value");
                try opts.append(a, v);
            } else if (matchFlagName(arg, "--log-dir")) {
                step_args.log_dir = takeFlagVal(rest, &i, "--log-dir") orelse return failUsage("--log-dir requires a value");
                has_log_dir = true;
            } else if (matchFlagName(arg, "--stem")) {
                step_args.stem = takeFlagVal(rest, &i, "--stem") orelse return failUsage("--stem requires a value");
                has_stem = true;
            } else if (matchFlagName(arg, "--licensed")) {
                const v = takeFlagVal(rest, &i, "--licensed") orelse return failUsage("--licensed requires a value");
                try licensed.append(a, v);
            } else if (matchFlagName(arg, "--group")) {
                const v = takeFlagVal(rest, &i, "--group") orelse return failUsage("--group requires a value");
                try groups.append(a, v);
            } else if (matchFlagName(arg, "--below")) {
                const v = takeFlagVal(rest, &i, "--below") orelse return failUsage("--below requires a value");
                try below.append(a, v);
            } else if (std.mem.eql(u8, arg, "--robot-paths-from-eb")) {
                step_args.robot_paths_from_eb = true;
            } else {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            }
        }
        if (!has_ec or !has_status or !has_log_dir or !has_stem) {
            return failUsage("exec licence-apply requires --easyconfig, --status, --log-dir, and --stem");
        }
        step_args.options = opts.items;
        step_args.licensed = licensed.items;
        step_args.groups = groups.items;
        step_args.below = below.items;
        return exitFromI32(licence_mod.step(a, &step_args));
    }

    if (std.mem.eql(u8, sub, "kvm")) {
        return exitFromI32(kvm_mod.main(a, rest));
    }

    if (std.mem.eql(u8, sub, "guest-job")) {
        if (rest.len == 1 and (std.mem.eql(u8, rest[0], "-h") or std.mem.eql(u8, rest[0], "--help"))) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec guest-job <SPEC>\n");
            return eb.Exit.ok;
        }
        if (rest.len != 1) return failUsage("exec guest-job requires <SPEC>");
        return exitFromI32(guest_mod.guestJob(a, rest[0]));
    }

    if (std.mem.eql(u8, sub, "guest-home")) {
        if (rest.len == 1 and (std.mem.eql(u8, rest[0], "-h") or std.mem.eql(u8, rest[0], "--help"))) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec guest-home <SELECTED> <VERIFIED>\n");
            return eb.Exit.ok;
        }
        if (rest.len != 2) return failUsage("exec guest-home requires <SELECTED> <VERIFIED>");
        return exitFromI32(guest_mod.guestHome(a, rest[0], rest[1]));
    }

    if (std.mem.eql(u8, sub, "receipt")) {
        if (rest.len == 0) return failUsage("exec receipt requires an operation and arguments");
        if (rest.len == 1 and (std.mem.eql(u8, rest[0], "-h") or std.mem.eql(u8, rest[0], "--help"))) {
            _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec receipt <ARGS>...\n");
            return eb.Exit.ok;
        }
        return exitFromI32(receipt_mod.main(a, rest));
    }

    if (std.mem.eql(u8, sub, "staged-prepare")) {
        var gid: ?u32 = null;
        var context_path: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec staged-prepare [--gid <GID>] <CONTEXT>\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--gid")) {
                const raw = takeFlagVal(rest, &i, "--gid") orelse return failUsage("--gid requires a value");
                gid = std.fmt.parseInt(u32, raw, 10) catch return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --gid", .{raw}));
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            } else if (context_path == null) {
                context_path = arg;
            } else {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            }
        }
        const ctx = context_path orelse return failUsage("exec staged-prepare requires <CONTEXT>");
        return exitFromI32(staged_prepare_mod.main(a, gid, ctx));
    }

    if (std.mem.eql(u8, sub, "update-checkout")) {
        var git_bin: ?[]const u8 = null;
        var repo: ?[]const u8 = null;
        var branch: ?[]const u8 = null;
        var modes: ?checkout_mod.Modes = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec update-checkout --git <GIT> --repo <REPO> [--branch <BRANCH>] --modes easyconfigs|easyblocks\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--git")) {
                git_bin = takeFlagVal(rest, &i, "--git") orelse return failUsage("--git requires a value");
            } else if (matchFlagName(arg, "--repo")) {
                repo = takeFlagVal(rest, &i, "--repo") orelse return failUsage("--repo requires a value");
            } else if (matchFlagName(arg, "--branch")) {
                branch = takeFlagVal(rest, &i, "--branch") orelse return failUsage("--branch requires a value");
            } else if (matchFlagName(arg, "--modes")) {
                const raw = takeFlagVal(rest, &i, "--modes") orelse return failUsage("--modes requires a value");
                if (std.mem.eql(u8, raw, "easyconfigs")) {
                    modes = .easyconfigs;
                } else if (std.mem.eql(u8, raw, "easyblocks")) {
                    modes = .easyblocks;
                } else {
                    return failUsage(try std.fmt.allocPrint(a, "invalid value `{s}` for --modes", .{raw}));
                }
            } else {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            }
        }
        const g = git_bin orelse return failUsage("--git is required");
        const r = repo orelse return failUsage("--repo is required");
        const m = modes orelse return failUsage("--modes is required");
        return exitFromI32(checkout_mod.main(a, g, r, branch, m));
    }

    if (std.mem.eql(u8, sub, "force-flags")) {
        var git_bin: ?[]const u8 = null;
        var sendmail: ?[]const u8 = null;
        var repo: ?[]const u8 = null;
        var list_file: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                _ = try eb.writeStdoutChecked(a, "Usage: eb-pipeline exec force-flags --git <GIT> [--sendmail <SENDMAIL>] --repo <REPO> <LIST>\n");
                return eb.Exit.ok;
            } else if (matchFlagName(arg, "--git")) {
                git_bin = takeFlagVal(rest, &i, "--git") orelse return failUsage("--git requires a value");
            } else if (matchFlagName(arg, "--sendmail")) {
                sendmail = takeFlagVal(rest, &i, "--sendmail") orelse return failUsage("--sendmail requires a value");
            } else if (matchFlagName(arg, "--repo")) {
                repo = takeFlagVal(rest, &i, "--repo") orelse return failUsage("--repo requires a value");
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            } else if (list_file == null) {
                list_file = arg;
            } else {
                return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
            }
        }
        const g = git_bin orelse return failUsage("--git is required");
        const r = repo orelse return failUsage("--repo is required");
        const lf = list_file orelse return failUsage("exec force-flags requires <LIST>");
        return exitFromI32(force_flags_mod.main(a, g, sendmail, r, lf, envp));
    }

    return exec_mod.dispatch(a, args);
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

const PullUnit = run_mod.PullUnits;

/// The units of a shard plan as one unit named `pull`.
/// `schedule.json` orders the builds, so the units are not separate allocations.
/// Units that do not share one role are refused.
fn pullUnit(a: Allocator, units: []const plan_mod.Unit) Allocator.Error!PullUnit {
    if (units.len == 0) return .{ .ok = units };
    var lines: std.ArrayList(list_mod.ListLine) = .empty;
    var exec_lines: std.ArrayList(list_mod.ListLine) = .empty;
    var materialized = false;
    var footprint: ?u64 = null;
    var missing: u32 = 0;
    for (units) |u| {
        if (u.role != units[0].role) {
            return .{ .err = "--pull needs a shard plan whose units build on one kind of node; this plan has CPU prerequisites" };
        }
        if (u.exec_lines != null) materialized = true;
        if (u.footprint) |f| {
            footprint = (footprint orelse 0) +| f;
        } else {
            missing +|= 1;
        }
        for (u.lines, 0..) |line, i| {
            try lines.append(a, line);
            try exec_lines.append(a, u.execLine(i));
        }
    }
    const one = try a.alloc(plan_mod.Unit, 1);
    one[0] = .{
        .name = "pull",
        .kind = .shard,
        .role = units[0].role,
        .lines = try lines.toOwnedSlice(a),
        .footprint = footprint,
        .missing_footprints = missing,
        .exec_lines = if (materialized) try exec_lines.toOwnedSlice(a) else null,
    };
    return .{ .ok = one };
}

fn bareUnit(name: []const u8, kind: plan_mod.UnitKind, role: resolve.Role) plan_mod.Unit {
    return .{ .name = name, .kind = kind, .role = role, .lines = &.{} };
}

test "pull refuses a plan whose units do not share a role" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const units = [_]plan_mod.Unit{
        bareUnit("cpu-prerequisites", .cpu_prerequisites, .cpu),
        bareUnit("saved-01", .shard, .build),
    };
    const got = try pullUnit(arena.allocator(), &units);
    try std.testing.expect(got == .err);
    try std.testing.expect(std.mem.indexOf(u8, got.err, "CPU prerequisites") != null);
}

test "pull reserves the sum of present footprints and one default for each missing one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var first = bareUnit("saved-01", .shard, .build);
    var second = bareUnit("saved-02", .shard, .build);
    first.footprint = 111;
    second.footprint = 222;
    const units = [_]plan_mod.Unit{ first, second };
    const got = try pullUnit(arena.allocator(), &units);
    try std.testing.expect(got == .ok);
    try std.testing.expectEqual(@as(u64, 333), got.ok[0].admittedFootprint(10));
    second.footprint = null;
    const mixed = [_]plan_mod.Unit{ first, second };
    const part = try pullUnit(arena.allocator(), &mixed);
    try std.testing.expectEqual(@as(u64, 121), part.ok[0].admittedFootprint(10));
    first.footprint = null;
    const none = [_]plan_mod.Unit{ first, second };
    const empty = try pullUnit(arena.allocator(), &none);
    try std.testing.expectEqual(@as(u64, 20), empty.ok[0].admittedFootprint(10));
    first.footprint = std.math.maxInt(u64);
    second.footprint = 1;
    const overflow = [_]plan_mod.Unit{ first, second };
    const capped = try pullUnit(arena.allocator(), &overflow);
    try std.testing.expectEqual(std.math.maxInt(u64), capped.ok[0].admittedFootprint(10));
}

test "a unit with no footprint admits one default" {
    const bare = bareUnit("all", .all, .build);
    try std.testing.expectEqual(@as(u64, 500), bare.admittedFootprint(500));
    try std.testing.expectEqual(@as(u64, 0), bare.admittedFootprint(null));
    var present = bare;
    present.footprint = 111;
    try std.testing.expectEqual(@as(u64, 111), present.admittedFootprint(500));
}

test "pull collapses units that share a role into one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const units = [_]plan_mod.Unit{
        bareUnit("saved-01", .shard, .build),
        bareUnit("saved-02", .shard, .build),
    };
    const got = try pullUnit(arena.allocator(), &units);
    try std.testing.expect(got == .ok);
    try std.testing.expectEqual(@as(usize, 1), got.ok.len);
    try std.testing.expectEqualStrings("pull", got.ok[0].name);
    try std.testing.expect(got.ok[0].role == .build);
    try std.testing.expect(got.ok[0].kind == .shard);
}

// ---------- Subcommand: run-fill (hidden internal node agent) ----------

fn fillNumber(comptime T: type, text: []const u8) ?T {
    return std.fmt.parseInt(T, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

fn cmdRunFill(a: Allocator, args: []const []const u8, env_map: zc.env.Env) !u8 {
    var spec_path: ?[]const u8 = null;
    var report_path: ?[]const u8 = null;
    var plan_dir: ?[]const u8 = null;
    var worker: ?[]const u8 = null;
    var cores: ?u32 = null;
    var opts: fill_mod.Options = .{ .spec_path = null, .report_path = "", .plan_dir = "", .worker = "" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (matchFlagName(arg, "--spec")) {
            spec_path = takeFlagVal(args, &i, "--spec") orelse return failUsage("--spec requires a value");
        } else if (matchFlagName(arg, "--report")) {
            report_path = takeFlagVal(args, &i, "--report") orelse return failUsage("--report requires a value");
        } else if (matchFlagName(arg, "--plan-dir")) {
            plan_dir = takeFlagVal(args, &i, "--plan-dir") orelse return failUsage("--plan-dir requires a value");
        } else if (matchFlagName(arg, "--worker")) {
            worker = takeFlagVal(args, &i, "--worker") orelse return failUsage("--worker requires a value");
        } else if (matchFlagName(arg, "--cores")) {
            const v = takeFlagVal(args, &i, "--cores") orelse return failUsage("--cores requires a value");
            cores = fillNumber(u32, v) orelse return failUsage("--cores is a whole number");
        } else if (matchFlagName(arg, "--mem-mb")) {
            const v = takeFlagVal(args, &i, "--mem-mb") orelse return failUsage("--mem-mb requires a value");
            opts.mem_mb = fillNumber(u64, v) orelse return failUsage("--mem-mb is a whole number");
        } else if (matchFlagName(arg, "--walltime-s")) {
            const v = takeFlagVal(args, &i, "--walltime-s") orelse return failUsage("--walltime-s requires a value");
            opts.walltime_s = fillNumber(u64, v) orelse return failUsage("--walltime-s is a whole number");
        } else if (matchFlagName(arg, "--lease")) {
            const v = takeFlagVal(args, &i, "--lease") orelse return failUsage("--lease requires a value");
            opts.lease_s = fillNumber(u64, v) orelse return failUsage("--lease is a whole number");
        } else if (matchFlagName(arg, "--poll")) {
            const v = takeFlagVal(args, &i, "--poll") orelse return failUsage("--poll requires a value");
            opts.poll_s = fillNumber(u64, v) orelse return failUsage("--poll is a whole number");
        } else if (matchFlagName(arg, "--profiles")) {
            opts.profiles = takeFlagVal(args, &i, "--profiles") orelse return failUsage("--profiles requires a value");
        } else if (matchFlagName(arg, "--log-dir")) {
            opts.log_dir = takeFlagVal(args, &i, "--log-dir") orelse return failUsage("--log-dir requires a value");
        } else if (matchFlagName(arg, "--eb")) {
            opts.eb_bin = takeFlagVal(args, &i, "--eb") orelse return failUsage("--eb requires a value");
        } else if (matchFlagName(arg, "--eb-stack")) {
            opts.eb_stack = takeFlagVal(args, &i, "--eb-stack") orelse return failUsage("--eb-stack requires a value");
        } else {
            return failUsage(try std.fmt.allocPrint(a, "unexpected argument `{s}`", .{arg}));
        }
    }
    opts.spec_path = spec_path;
    if (spec_path == null and opts.log_dir.len == 0) return failUsage("--spec or --log-dir is required");
    opts.report_path = report_path orelse return failUsage("--report is required");
    opts.plan_dir = plan_dir orelse return failUsage("--plan-dir is required");
    opts.worker = worker orelse return failUsage("--worker is required");
    opts.cores = cores;
    if (cores != null and cores.? == 0) return failUsage("--cores is at least 1");
    if (opts.lease_s == 0) return failUsage("--lease is at least 1");
    return switch (try fill_mod.execute(a, opts, env_map)) {
        .ok => |c| c,
        .err => |e| failWith(e.code, e.msg),
    };
}

fn writeOwned(a: Allocator, path: []const u8, body: []const u8) !void {
    if (try eb.writeAtomic(a, path, body)) |e| {
        std.debug.print("cannot write {s}: {s}\n", .{ path, e });
        return error.TestUnexpectedResult;
    }
}

fn absent(path: []const u8) !void {
    try std.testing.expect(fileIdentity(path) == null);
}

test "run --locked compares the plan before resume, gates and output files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const envp: zc.proc.Envp = @ptrCast(std.c.environ);
    const env_map = zc.env.Env.fromEnvp(envp);

    const root = try std.fmt.allocPrint(a, "/tmp/eb-pipeline-run-locked-{d}-{d}", .{ linux.getpid(), eb.monoNanos() });
    defer eb.removeTree(a, root);
    const logs = try std.fs.path.join(a, &.{ root, "logs" });
    try native_exec.mkdirAllNative(a, logs);
    try native_exec.mkdirAllNative(a, try std.fs.path.join(a, &.{ root, "scratch" }));
    try native_exec.mkdirAllNative(a, try std.fs.path.join(a, &.{ root, "ecs" }));

    const site_path = try std.fs.path.join(a, &.{ root, "site.toml" });
    const list_path = try std.fs.path.join(a, &.{ root, "build.list" });
    const plan_path = try std.fs.path.join(a, &.{ root, "plan.json" });
    const attested_path = try std.fs.path.join(a, &.{ root, "attested.json" });
    const result_path = try std.fs.path.join(a, &.{ root, "result.json" });
    const metrics_path = try std.fs.path.join(a, &.{ root, "metrics.txt" });
    const summary_path = try std.fs.path.join(a, &.{ root, "summary.txt" });
    const resume_path = try std.fs.path.join(a, &.{ root, "resume.json" });

    const site = try std.fmt.allocPrint(a,
        \\schema_version = 1
        \\kind = "site"
        \\
        \\[site]
        \\name = "example"
        \\
        \\[scheduler]
        \\kind = "local"
        \\
        \\[[targets]]
        \\name = "cpu"
        \\
        \\[filesystems]
        \\scratch = "{s}/scratch"
        \\tmp = "{s}/scratch/tmp"
        \\build_path = "{s}/scratch/build"
        \\install_root = "{s}/software"
        \\log_root = "{s}/logs"
        \\
        \\[resume]
        \\enabled = true
        \\easyconfigs = ["{s}/ecs"]
        \\
    , .{ root, root, root, root, root, root });
    try writeOwned(a, site_path, site);
    try writeOwned(a, list_path, "Example-1.0.eb\n");
    try writeOwned(a, resume_path, "{\"kind\":\"result\",\"schema_version\":1}\n");

    const saved = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--run-id",     "nightly",
        "--log-stamp",  "20261117_090000",
        "--dry-run",    "--plan-out",
        plan_path,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.ok, saved);

    // No --run-id and no --log-stamp: the locked run takes both from the saved plan.
    const again = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        plan_path,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.ok, again);

    try writeOwned(a, list_path, "Example-1.1.eb\n");
    const differed = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        plan_path,      "--result",
        result_path,    "--metrics-file",
        metrics_path,   "--summary",
        summary_path,   "--verify-install",
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.refused, differed);
    try absent(result_path);
    try absent(metrics_path);
    try absent(summary_path);

    // The resume file is refused, and the plan still differs, so nothing is written.
    const resume_differs = try cmdRun(a, &.{
        "--site",          site_path,
        "--list",          list_path,
        "--target",        "cpu",
        "--build-type",    "production",
        "--locked",        plan_path,
        "--resume-result", resume_path,
        "--result",        result_path,
        "--metrics-file",  metrics_path,
        "--summary",       summary_path,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.refused, resume_differs);
    try absent(result_path);
    try absent(metrics_path);
    try absent(summary_path);

    try writeOwned(a, list_path, "Example-1.0.eb\n");
    const resume_matches = try cmdRun(a, &.{
        "--site",          site_path,
        "--list",          list_path,
        "--target",        "cpu",
        "--build-type",    "production",
        "--locked",        plan_path,
        "--resume-result", resume_path,
        "--result",        result_path,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.refused, resume_matches);
    const written = try eb.readTextFile(a, result_path, 4 * 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, written, "input_digest") != null);

    // A matching plan still runs --verify-install, which this site cannot satisfy.
    const verified = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        plan_path,      "--verify-install",
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.refused, verified);

    const pulled = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        plan_path,      "--pull",
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.usage, pulled);

    const aliased = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        plan_path,      "--plan-out",
        plan_path,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.usage, aliased);
    const kept = try eb.readTextFile(a, plan_path, 4 * 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, kept, "\"kind\": \"plan\"") != null);

    const attested = try std.mem.replaceOwned(u8, a, kept, ",\n  \"kind\": ", ",\n  \"input_attestation\": {\"proof\": {}, \"record_sha256\": \"ab\"},\n  \"kind\": ");
    try writeOwned(a, attested_path, attested);
    const attest_result = try std.fs.path.join(a, &.{ root, "attest-result.json" });
    const attest_refused = try cmdRun(a, &.{
        "--site",       site_path,
        "--list",       list_path,
        "--target",     "cpu",
        "--build-type", "production",
        "--dry-run",    "--locked",
        attested_path,  "--result",
        attest_result,
    }, env_map, envp);
    try std.testing.expectEqual(eb.Exit.refused, attest_refused);
    try absent(attest_result);
}

fn runWith(a: Allocator, head: []const []const u8, tail: []const []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, head);
    try args.appendSlice(a, tail);
    return cmdRun(a, args.items, env_map, envp);
}

test "run --site-approvals refuses an unlisted site file before gates and output files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const envp: zc.proc.Envp = @ptrCast(std.c.environ);
    const env_map = zc.env.Env.fromEnvp(envp);

    const root = try std.fmt.allocPrint(a, "/tmp/eb-pipeline-site-approvals-{d}-{d}", .{ linux.getpid(), eb.monoNanos() });
    defer eb.removeTree(a, root);
    try native_exec.mkdirAllNative(a, try std.fs.path.join(a, &.{ root, "logs" }));
    try native_exec.mkdirAllNative(a, try std.fs.path.join(a, &.{ root, "scratch" }));

    const site_path = try std.fs.path.join(a, &.{ root, "site.toml" });
    const list_path = try std.fs.path.join(a, &.{ root, "build.list" });
    const approvals = try std.fs.path.join(a, &.{ root, "approved.sha256" });
    const plain_plan = try std.fs.path.join(a, &.{ root, "plain.json" });
    const plan_path = try std.fs.path.join(a, &.{ root, "plan.json" });
    const result_path = try std.fs.path.join(a, &.{ root, "result.json" });

    const site = try std.fmt.allocPrint(a,
        \\schema_version = 1
        \\kind = "site"
        \\
        \\[site]
        \\name = "example"
        \\
        \\[scheduler]
        \\kind = "local"
        \\
        \\[[targets]]
        \\name = "cpu"
        \\
        \\[filesystems]
        \\scratch = "{s}/scratch"
        \\tmp = "{s}/scratch/tmp"
        \\build_path = "{s}/scratch/build"
        \\install_root = "{s}/software"
        \\log_root = "{s}/logs"
        \\
    , .{ root, root, root, root, root });
    try writeOwned(a, site_path, site);
    try writeOwned(a, list_path, "Example-1.0.eb\n");
    const digest = eb.sha256Hex(site);
    const listing = try std.fmt.allocPrint(a, "# approved\n{s}  site.toml\n", .{&digest});
    try writeOwned(a, approvals, listing);

    const base = [_][]const u8{
        "--site",
        site_path,
        "--list",
        list_path,
        "--target",
        "cpu",
        "--build-type",
        "production",
        "--run-id",
        "nightly",
        "--log-stamp",
        "20261117_090000",
    };
    try std.testing.expectEqual(eb.Exit.ok, try runWith(a, &base, &.{ "--dry-run", "--plan-out", plain_plan }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.ok, try runWith(a, &base, &.{ "--dry-run", "--plan-out", plan_path, "--site-approvals", approvals }, env_map, envp));
    try std.testing.expectEqualStrings(try eb.readTextFile(a, plain_plan, 4 * 1024 * 1024), try eb.readTextFile(a, plan_path, 4 * 1024 * 1024));
    const joined = try std.fmt.allocPrint(a, "--site-approvals={s}", .{approvals});
    try std.testing.expectEqual(eb.Exit.ok, try runWith(a, &base, &.{ "--dry-run", "--locked", plan_path, joined }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ "--dry-run", "--verify-install", "--site-approvals", approvals }, env_map, envp));

    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", "--site-approvals" }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", "--site-approvals=" }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", joined, joined }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", "--site-approvals", result_path }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", joined, "--plan-out", approvals }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ joined, "--result", approvals }, env_map, envp));
    try std.testing.expectEqualStrings(listing, try eb.readTextFile(a, approvals, 4096));

    const pinned = (try approveSite(a, approvals, site_path)).ok;
    try std.testing.expectEqualStrings(site, pinned);
    const loaded = (try site_mod.loadText(a, pinned, env_map, "production")).ok;
    var planner = plan_mod.Planner.init(.{
        .site = &loaded,
        .site_file = try siteFileCanonical(a, site_path),
        .target = &loaded.targets[0],
        .run_id = "nightly",
        .log_stamp = "20261117_090000",
    }, list_path);
    const from_disk = (try watch_mod.computeInputs(a, &planner)).ok.site_file;
    planner.scope.site_bytes = pinned;
    const from_bytes = (try watch_mod.computeInputs(a, &planner)).ok.site_file;
    try std.testing.expectEqualStrings(from_disk.path, from_bytes.path);
    try std.testing.expectEqual(from_disk.size, from_bytes.size);
    try std.testing.expectEqualStrings(from_disk.sha256, from_bytes.sha256);

    try writeOwned(a, site_path, try std.mem.concat(a, u8, &.{ site, "\n" }));
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ "--dry-run", joined }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ joined, "--result", result_path, "--plan-out", result_path }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ joined, "--locked", result_path }, env_map, envp));
    try absent(result_path);

    // The file on disk no longer parses, so success shows the pinned bytes were used.
    try writeOwned(a, site_path, "not a site file\n");
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ "--dry-run", joined, "--verify-install" }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{"--dry-run"}, env_map, envp));
    try std.testing.expectEqual(eb.Exit.usage, try runCheck(a, .{ .site_path = site_path }, env_map, envp));
    try std.testing.expectEqual(eb.Exit.ok, try runCheck(a, .{ .site_path = site_path, .site_bytes = pinned }, env_map, envp));
    try std.testing.expect((try loadSiteText(a, site_path, pinned, "production", env_map)) == .ok);
    const after_swap = (try watch_mod.computeInputs(a, &planner)).ok.site_file;
    try std.testing.expectEqualStrings(from_disk.sha256, after_swap.sha256);

    try writeOwned(a, site_path, site);
    try writeOwned(a, approvals, "# nothing approved\n");
    try std.testing.expectEqual(eb.Exit.refused, try runWith(a, &base, &.{ "--dry-run", joined }, env_map, envp));
    try writeOwned(a, approvals, try std.mem.concat(a, u8, &.{ listing, "not a digest\n" }));
    try std.testing.expectEqual(eb.Exit.usage, try runWith(a, &base, &.{ "--dry-run", joined }, env_map, envp));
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
    _ = locked_mod;
    _ = env_diff_mod;
    _ = approval_mod;
    _ = elf_check;
    _ = offline_mod;
    _ = batch_mod;
    _ = fill_mod;
    _ = @import("memory_limit.zig");
    _ = summary_mod;
    _ = attest_mod;
    _ = audit_mod;
    _ = closure_mod;
    _ = completions_mod;
    _ = run_mod;
    _ = @import("worker_status.zig");
    _ = watch_mod;
    _ = @import("lint.zig");
    _ = @import("lock_owner.zig");
    _ = @import("select.zig");
    _ = @import("eessi.zig");
    _ = anchor_mod;
    _ = built_source_mod;
    _ = checkout_mod;
    _ = easyblocks_pins_mod;
    _ = exec_mod;
    _ = force_flags_mod;
    _ = guest_mod;
    _ = install_mod;
    _ = kvm_mod;
    _ = licence_mod;
    _ = receipt_mod;
    _ = staged_prepare_mod;
}

//! Shell completion scripts and section 1 man page generator for `eb-pipeline`.
//! Writes output files with `O_NOFOLLOW` so preexisting symlinks are never followed.

const std = @import("std");
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const Shell = enum {
    bash,
    zsh,
    fish,

    pub fn parse(s: []const u8) ?Shell {
        if (std.mem.eql(u8, s, "bash")) return .bash;
        if (std.mem.eql(u8, s, "zsh")) return .zsh;
        if (std.mem.eql(u8, s, "fish")) return .fish;
        return null;
    }

    pub fn fileName(self: Shell) []const u8 {
        return switch (self) {
            .bash => "eb-pipeline.bash",
            .zsh => "_eb-pipeline",
            .fish => "eb-pipeline.fish",
        };
    }
};

fn writeNoFollow(a: Allocator, path: []const u8, bytes: []const u8) !?[]u8 {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) {
            native_exec.mkdirAllNative(a, dir) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail });
            };
        }
    }
    const fd = zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o644) catch |err| {
        return try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ path, try eb.formatOsError(a, err) });
    };
    defer zc.sys.close(fd);
    zc.sys.writeAll(fd, bytes) catch |err| {
        return try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ path, try eb.formatOsError(a, err) });
    };
    return null;
}

pub fn writeCompletions(a: Allocator, shell: Shell, out_dir: []const u8) !?[]u8 {
    native_exec.mkdirAllNative(a, out_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ out_dir, detail });
    };
    const path = try std.fs.path.join(a, &.{ out_dir, shell.fileName() });
    const body = switch (shell) {
        .bash => BASH_COMPLETION,
        .zsh => ZSH_COMPLETION,
        .fish => FISH_COMPLETION,
    };
    return writeNoFollow(a, path, body);
}

pub fn writeMan(a: Allocator, out_dir: []const u8) !?[]u8 {
    native_exec.mkdirAllNative(a, out_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ out_dir, detail });
    };
    const path = try std.fs.path.join(a, &.{ out_dir, "eb-pipeline.1" });
    const body = try std.fmt.allocPrint(
        a,
        MAN_PAGE_HEAD ++ "{s}" ++ MAN_PAGE_BODY ++ "{s}\n",
        .{ build_options.version, build_options.version },
    );
    return writeNoFollow(a, path, body);
}

const BASH_COMPLETION =
    \\_eb__pipeline() {
    \\    local i cur prev opts cmd
    \\    COMPREPLY=()
    \\    if [[ "${BASH_VERSINFO[0]}" -ge 4 ]]; then
    \\        cur="$2"
    \\    else
    \\        cur="${COMP_WORDS[COMP_CWORD]}"
    \\    fi
    \\    prev="$3"
    \\    cmd=""
    \\    opts=""
    \\
    \\    for i in "${COMP_WORDS[@]:0:COMP_CWORD}"; do
    \\        case "${cmd},${i}" in
    \\            ",$1") cmd="eb__pipeline" ;;
    \\            eb__pipeline,audit) cmd="eb__pipeline__audit" ;;
    \\            eb__pipeline,check) cmd="eb__pipeline__check" ;;
    \\            eb__pipeline,closure) cmd="eb__pipeline__closure" ;;
    \\            eb__pipeline,completions) cmd="eb__pipeline__completions" ;;
    \\            eb__pipeline,explain) cmd="eb__pipeline__explain" ;;
    \\            eb__pipeline,help) cmd="eb__pipeline__help" ;;
    \\            eb__pipeline,init) cmd="eb__pipeline__init" ;;
    \\            eb__pipeline,install) cmd="eb__pipeline__install" ;;
    \\            eb__pipeline,man) cmd="eb__pipeline__man" ;;
    \\            eb__pipeline,metrics) cmd="eb__pipeline__metrics" ;;
    \\            eb__pipeline,plan) cmd="eb__pipeline__plan" ;;
    \\            eb__pipeline,run) cmd="eb__pipeline__run" ;;
    \\            eb__pipeline,schema) cmd="eb__pipeline__schema" ;;
    \\            eb__pipeline,status) cmd="eb__pipeline__status" ;;
    \\            eb__pipeline,targets) cmd="eb__pipeline__targets" ;;
    \\            eb__pipeline,verify) cmd="eb__pipeline__verify" ;;
    \\            eb__pipeline,watch) cmd="eb__pipeline__watch" ;;
    \\        esac
    \\    done
    \\
    \\    case "${cmd}" in
    \\        eb__pipeline)
    \\            opts="-h -V --help --version check schema init explain targets status metrics plan run verify watch audit closure install completions man help"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__check)
    \\            opts="-h --help --site --lists-dir --list --target --stack-checks --probe-tools --check-from-commit --easyconfigs-repo --easyblocks-repo --easybuild-version --gap-out --generation --shadow --licences --installed --built-sources --write-built-sources"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__install)
    \\            opts="-h --help --site --verify --tool"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__init)
    \\            opts="-h --help --template --out --list --hints"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__explain)
    \\            opts="-h --help --site --target --build-type --format"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__targets)
    \\            opts="-h --help --site --format"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__status)
    \\            opts="-h --help --site --last --target --problems-only --lines --durations --compare --format"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__metrics)
    \\            opts="-h --help --result --format"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__plan)
    \\            opts="-h --help --site --target --list --package-plan --verify-package-plan --build-type --run-id --log-stamp --offline-bundle --require-offline --force --shard-plan --out"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__run)
    \\            opts="-h --help --site --site-approvals --target --list --package-plan --verify-package-plan --build-type --run-id --log-stamp --offline-bundle --require-offline --force --shard-plan --pull --static --dry-run --result --env-diff --plan-out --locked --metrics-file --oom-preflight --node --summary --resume-result --verify-install --check-licences --check-built-sources"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__watch)
    \\            opts="-h --help --site --target --build-type --run-id --log-stamp --dry-run --adopt --plan-out --result"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__audit)
    \\            opts="-h --help --site --target --findings --cve --strict --out-dir"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__verify)
    \\            opts="-h --help --site --list --recorded-list --target --from"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__closure)
    \\            opts="-h --help publish verify"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__completions)
    \\            opts="-h --help --shell --out-dir"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\        eb__pipeline__man)
    \\            opts="-h --help --out-dir"
    \\            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
    \\            return 0
    \\            ;;
    \\    esac
    \\}
    \\complete -F _eb__pipeline -o nosort -o bashdefault -o default eb-pipeline
    \\
;

const ZSH_COMPLETION =
    \\#compdef eb-pipeline
    \\
    \\_eb-pipeline() {
    \\    local -a commands
    \\    commands=(
    \\        'check:Parse and validate a site file'
    \\        'schema:Print the site file reference'
    \\        'init:Write a starter site file from a built-in template'
    \\        'explain:Print the resolved configuration of one or all targets'
    \\        'targets:Print the target names in file order'
    \\        'status:Print the last runs under the log root'
    \\        'metrics:Print Prometheus text or JSON status for one result file'
    \\        'plan:Compute phases, launch lines, environments and tool calls'
    \\        'run:Execute the plan phases as subprocesses'
    \\        'verify:Recompute the input record and check its inclusion proof'
    \\        'watch:Rebuild recorded installs an EESSI change reaches'
    \\        'audit:Run eb-stack vulnerability checks and collect rebuild lists'
    \\        'closure:Publish or verify signed relocatable software closures'
    \\        'install:Install the release binaries the site file pins, or verify them'
    \\        'completions:Generate shell completion scripts'
    \\        'man:Generate a section 1 man page'
    \\        'help:Print help'
    \\    )
    \\    _describe -t commands 'eb-pipeline command' commands
    \\}
    \\
    \\_eb-pipeline "$@"
    \\
;

const FISH_COMPLETION =
    \\function __fish_eb_pipeline_needs_command
    \\    set -l cmd (commandline -opc)
    \\    if test (count $cmd) -eq 1
    \\        return 0
    \\    end
    \\    return 1
    \\end
    \\
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s h -l help -d 'Print help'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s V -l version -d 'Print version'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "check" -d 'Parse and validate a site file'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "schema" -d 'Print the site file reference'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "init" -d 'Write a starter site file from a built-in template'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "explain" -d 'Print the resolved configuration of one or all targets'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "targets" -d 'Print the target names in file order'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "status" -d 'Print the last runs under the log root'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "metrics" -d 'Print Prometheus text or JSON status for one result file'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "plan" -d 'Compute phases, launch lines, environments and tool calls'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "run" -d 'Execute the plan phases as subprocesses'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "verify" -d 'Recompute the input record and check its inclusion proof'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "watch" -d 'Rebuild recorded installs an EESSI change reaches'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "audit" -d 'Run eb-stack vulnerability checks and collect rebuild lists'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "closure" -d 'Publish or verify signed relocatable software closures'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "install" -d 'Install the release binaries the site file pins, or verify them'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "completions" -d 'Generate shell completion scripts'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "man" -d 'Generate a section 1 man page'
    \\complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "help" -d 'Print help'
    \\
;

const MAN_PAGE_HEAD =
    \\.ie \n(.g .ds Aq \(aq
    \\.el .ds Aq '
    \\.TH eb-pipeline 1  "eb-pipeline 
;

const MAN_PAGE_BODY =
    \\" 
    \\.SH NAME
    \\eb\-pipeline \- Site\-neutral EasyBuild pipeline driver configured by a per\-site TOML file
    \\.SH SYNOPSIS
    \\\fBeb\-pipeline\fR [\fB\-h\fR|\fB\-\-help\fR] [\fB\-V\fR|\fB\-\-version\fR] <\fIsubcommands\fR>
    \\.SH DESCRIPTION
    \\Site\-neutral EasyBuild pipeline driver configured by a per\-site TOML file
    \\.SH OPTIONS
    \\.TP
    \\\fB\-h\fR, \fB\-\-help\fR
    \\Print help (see a summary with \*(Aq\-h\*(Aq)
    \\.TP
    \\\fB\-V\fR, \fB\-\-version\fR
    \\Print version
    \\.SH SUBCOMMANDS
    \\.TP
    \\eb\-pipeline\-check(1)
    \\Parse and validate a site file
    \\.TP
    \\eb\-pipeline\-schema(1)
    \\Print the site file reference: every key, type, default and meaning
    \\.TP
    \\eb\-pipeline\-init(1)
    \\Write a starter site file from a built\-in template
    \\.TP
    \\eb\-pipeline\-explain(1)
    \\Print the resolved configuration of one or all targets
    \\.TP
    \\eb\-pipeline\-targets(1)
    \\Print the target names in file order, for a CI matrix or a shell loop
    \\.TP
    \\eb\-pipeline\-status(1)
    \\Print the last runs under the log root, newest first, from their summaries
    \\.TP
    \\eb\-pipeline\-metrics(1)
    \\Print Prometheus text, or a short JSON status, for one result file
    \\.TP
    \\eb\-pipeline\-plan(1)
    \\Compute phases, launch lines, environments and tool calls without executing
    \\.TP
    \\eb\-pipeline\-run(1)
    \\Execute the plan\*(Aqs phases as subprocesses
    \\.TP
    \\eb\-pipeline\-verify(1)
    \\Recompute the input record and check its inclusion proof
    \\.TP
    \\eb\-pipeline\-watch(1)
    \\Rebuild the recorded installs an EESSI change reaches, in dependency order
    \\.TP
    \\eb\-pipeline\-audit(1)
    \\Run eb\-stack vulnerability checks and collect rebuild lists
    \\.TP
    \\eb\-pipeline\-closure(1)
    \\Publish or verify signed relocatable software closures via eb\-local and eb\-stack ledger
    \\.TP
    \\eb\-pipeline\-install(1)
    \\Install the release binaries the site file pins, or verify them
    \\.TP
    \\eb\-pipeline\-help(1)
    \\Print this message or the help of the given subcommand(s)
    \\.SH EXTRA
    \\Examples:
    \\  eb\-pipeline init \-\-template small\-cluster \-\-out site.toml
    \\  eb\-pipeline check \-\-site site.toml
    \\  eb\-pipeline check \-\-list stack.yml \-\-check\-from\-commit \-\-easyconfigs\-repo DIR
    \\  eb\-pipeline check \-\-site site.toml \-\-gap\-out DIR \-\-generation NAME \-\-shadow
    \\  eb\-pipeline targets \-\-site site.toml \-\-format json
    \\  eb\-pipeline plan \-\-site site.toml \-\-list list.txt \-\-target cpu \-\-build\-type production \-\-out plan.json
    \\  eb\-pipeline run \-\-site site.toml \-\-list list.txt \-\-target cpu \-\-build\-type production \-\-result result.json
    \\  eb\-pipeline watch \-\-site site.toml \-\-target cpu \-\-build\-type production \-\-dry\-run
    \\  eb\-pipeline audit \-\-site site.toml \-\-target cpu \-\-findings findings.csv \-\-out\-dir audit
    \\  eb\-pipeline closure publish \-\-site site.toml \-\-out demo.tar.zst demo/1.0
    \\  eb\-pipeline closure verify \-\-site site.toml demo.tar.zst
    \\  eb\-pipeline metrics \-\-result result.json
    \\
    \\Companion commands from this package:
    \\  eb\-retry\-list
    \\  eb\-shard\-weights
    \\  eb\-test\-map
    \\  eb\-junit
    \\  eb\-cvmfs
    \\  eb\-admin\-report
    \\
    \\Configuration: most flags fall back to an EB_PIPELINE_<FLAG> variable
    \\(EB_PIPELINE_SITE, EB_PIPELINE_LIST, EB_PIPELINE_PACKAGE_PLAN,
    \\EB_PIPELINE_TARGET, EB_PIPELINE_BUILD_TYPE, EB_PIPELINE_RUN_ID,
    \\EB_PIPELINE_LOG_STAMP, EB_PIPELINE_LISTS_DIR, EB_PIPELINE_RESULT); a flag on
    \\the command line wins. Flags such as \-\-out, \-\-dry\-run and \-\-shard\-plan have no
    \\variable; the environment reference lists which do.
    \\EB_PIPELINE__SECTION__KEY=value sets one site file value, for example
    \\EB_PIPELINE__FILESYSTEMS__SCRATCH=/scratch/eb; the result is validated like the
    \\file.
    \\
    \\Output streams: stdout carries plan, explain, schema, init, status, targets and
    \\metrics, and verify, and run \-\-dry\-run or watch \-\-dry\-run output only. Events go to stderr
    \\as `LEVEL [phase] target: message`. The result JSON goes to \-\-result, a run\*(Aqs
    \\requested plan JSON to \-\-plan\-out, and each run\*(Aqs summary to summary.json and
    \\summary.html in its run directory,
    \\<log_root>/<log\-stamp>/. Run \-\-metrics\-file atomically replaces a Prometheus
    \\text file when the run ends. `metrics` exits 0 when it can read the file,
    \\including when the run itself failed.
    \\
    \\Exit codes:
    \\   0  all requested work completed
    \\   1  work attempted and failed (a build line or a phase); see the result file
    \\   2  usage error, invalid site file, or a tool below its minimum version
    \\  75  a resource is temporarily unavailable or a step is pending; rerun
    \\  78  refused by a precondition, by admission or by eb\-staged\-rebuild; lines
    \\      built before the refusal stay built, see the result file
    \\ 130  interrupted by SIGINT, after the running child ended
    \\ 143  interrupted by SIGTERM, after the running child ended
    \\
    \\Sibling tool codes are mapped explicitly:
    \\  eb\-stack stack admit
    \\                    0 admitted, 78 refused, 1 failed, 2 usage
    \\  eb\-stack stack shard
    \\                    the code in shards.planner_exit_unsharded (default 3) means
    \\                    unsharded; the run continues
    \\  eb\-staged\-rebuild 2 is a refusal there; the driver records it as refused
    \\                    (exit 78), 75 as pending (exit 75), any other non\-zero as failed
    \\  eb\-keep\-logs      rotate 75 means another rotate holds the log root\*(Aqs lock;
    \\                    the logs phase is recorded as skipped, any other non\-zero
    \\                    as failed
    \\A signal (130, 143) or a usage error (2) ends the run with that code. Otherwise,
    \\when several apply: 1, then 78, then 75, then 0. Codes are never summed.
    \\.SH VERSION
    \\v
;

test "Shell.parse accepts bash, zsh, fish" {
    try std.testing.expectEqual(Shell.bash, Shell.parse("bash").?);
    try std.testing.expectEqual(Shell.zsh, Shell.parse("zsh").?);
    try std.testing.expectEqual(Shell.fish, Shell.parse("fish").?);
    try std.testing.expect(Shell.parse("pwsh") == null);
}

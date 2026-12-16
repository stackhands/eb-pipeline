use clap::parser::ValueSource;
use clap::{ArgMatches, Args, CommandFactory, FromArgMatches, Parser, Subcommand, ValueEnum};
use clap_complete::{generate_to, shells};
use eb_pipeline::exit::{self, Fail};
use eb_pipeline::package_plan;
use eb_pipeline::plan::{build_plan, read_units, Planner};
use eb_pipeline::resolve::{explain, Scope};
use eb_pipeline::run::{apply_pending_signal, install_handlers, log, run, Options, RunResult};
use eb_pipeline::{
    audit, closure, easystack, eessi, from_commit, metrics, notify, sbom, schema, site,
    stack_checks, summary, templates, tools, util, watch,
};
use serde::Serialize;
use std::path::{Path, PathBuf};
use std::time::Instant;

const ROOT_HELP: &str = "\
Examples:
  eb-pipeline init --template small-cluster --out site.toml
  eb-pipeline check --site site.toml
  eb-pipeline check --list stack.yml --check-from-commit --easyconfigs-repo DIR
  eb-pipeline check --site site.toml --gap-out DIR --generation NAME --shadow
  eb-pipeline targets --site site.toml --format json
  eb-pipeline plan --site site.toml --list list.txt --target cpu --build-type production --out plan.json
  eb-pipeline run --site site.toml --list list.txt --target cpu --build-type production --result result.json
  eb-pipeline watch --site site.toml --target cpu --build-type production --dry-run
  eb-pipeline audit --site site.toml --target cpu --findings findings.csv --out-dir audit
  eb-pipeline closure publish --site site.toml --out demo.tar.zst demo/1.0
  eb-pipeline closure verify --site site.toml demo.tar.zst
  eb-pipeline metrics --result result.json

Companion commands from this package:
  eb-retry-list
  eb-shard-weights
  eb-test-map
  eb-junit
  eb-cvmfs
  eb-admin-report

Configuration: most flags fall back to an EB_PIPELINE_<FLAG> variable
(EB_PIPELINE_SITE, EB_PIPELINE_LIST, EB_PIPELINE_PACKAGE_PLAN,
EB_PIPELINE_TARGET, EB_PIPELINE_BUILD_TYPE, EB_PIPELINE_RUN_ID,
EB_PIPELINE_LOG_STAMP, EB_PIPELINE_LISTS_DIR, EB_PIPELINE_RESULT); a flag on
the command line wins. Flags such as --out, --dry-run and --shard-plan have no
variable; the environment reference lists which do.
EB_PIPELINE__SECTION__KEY=value sets one site file value, for example
EB_PIPELINE__FILESYSTEMS__SCRATCH=/scratch/eb; the result is validated like the
file.

Output streams: stdout carries plan, explain, schema, init, status, targets and
metrics, and verify, and run --dry-run or watch --dry-run output only. Events go to stderr
as `LEVEL [phase] target: message`. The result JSON goes to --result, a run's
requested plan JSON to --plan-out, and each run's summary to summary.json and
summary.html in its run directory,
<log_root>/<log-stamp>/. Run --metrics-file atomically replaces a Prometheus
text file when the run ends. `metrics` exits 0 when it can read the file,
including when the run itself failed.

";

const WATCH_EXIT: &str = "\
Exit codes of watch:
  0    nothing to rebuild: no install is recorded, EESSI is as recorded, or no
       recorded install needs a rebuild; --dry-run printed the plan; --adopt
       recorded the installs; or the rebuild succeeded
  1    the rebuild failed, an eb-stack call failed, or the record, state
       file, plan or rebuild list could not be read or written
  2    invalid arguments or site file, or eb-stack below its min_version
  75   another watch of the target holds its lock, the module environment did
       not load, the EESSI repository or a module tree cannot be read, or the
       repository holds a newer generation directory than the loaded EESSI
       version (watch only detects that; --adopt skips the check)
  78   [watch] is off, the module environment loads no EESSI, recorded installs
       were built against another EESSI version or CPU subdirectory, eb-stack is
       missing, or no easyconfig tree has the easyconfig of a vanished module
  130  SIGINT
  143  SIGTERM
The rebuild's exit code is watch's, so its phases' 75 and 78 pass through.
";

#[derive(Parser)]
#[command(
    name = "eb-pipeline",
    version,
    about = "Site-neutral EasyBuild pipeline driver configured by a per-site TOML file",
    after_long_help = format!("{ROOT_HELP}{}", exit::TABLE),
    after_help = exit::TABLE,
)]
struct Cli {
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Parse and validate a site file.
    Check {
        /// Site file.
        #[arg(
            long,
            env = "EB_PIPELINE_SITE",
            required_unless_present = "check_from_commit"
        )]
        site: Option<PathBuf>,
        /// Directory that must hold every build list a target names.
        #[arg(long, env = "EB_PIPELINE_LISTS_DIR")]
        lists_dir: Option<PathBuf>,
        /// Run each needed tool's `--version` and enforce min_version. On a
        /// `local` site, also warn when this host lacks `eb` or the module
        /// tool EasyBuild uses. Needs `--site`.
        #[arg(long)]
        probe_tools: bool,
        /// Build list or easystack to pass to requested eb-stack checks.
        #[arg(long, env = "EB_PIPELINE_LIST")]
        list: Option<PathBuf>,
        /// Limit target-dependent settings to this target.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: Option<String>,
        /// Comma-separated eb-stack checks to run before any allocation.
        #[arg(long, value_delimiter = ',', requires = "list", value_enum)]
        stack_checks: Vec<stack_checks::StackCheck>,
        /// Ask `eb-stack stack from-commit` whether pins are already in the
        /// EasyBuild release tag.
        #[arg(long, requires = "list")]
        check_from_commit: bool,
        /// easybuild-easyconfigs checkout for `from-commit` pins.
        #[arg(long, requires = "check_from_commit")]
        easyconfigs_repo: Option<PathBuf>,
        /// easybuild-easyblocks checkout for `include-easyblocks-from-commit`.
        #[arg(long, requires = "check_from_commit")]
        easyblocks_repo: Option<PathBuf>,
        /// EasyBuild release `X.Y.Z`. Overrides `eb-X.Y.Z` in the list file name.
        #[arg(long, requires = "check_from_commit")]
        easybuild_version: Option<String>,
        #[command(flatten)]
        gap: eb_pipeline::gap::GapArgs,
        /// Check every easyconfig of a licensed package in
        /// filesystems.configs_repo against [licences]: below its threshold
        /// it needs a group, at or above it the recipe or a patch it applies
        /// carries the licence key check. Exits 1 on a problem. Needs `--site`.
        #[arg(long, requires = "site")]
        licences: bool,
        /// Check what is installed under these software trees, or under
        /// licences.audit_roots when none is named, against [licences]: the
        /// group and others' permissions of each version directory, the
        /// licence check in the binaries of an exempt version, and closed
        /// build logs. Exits 1 on a problem. Needs `--site`.
        #[arg(long, requires = "site", num_args = 0.., value_name = "ROOT")]
        installed: Option<Vec<PathBuf>>,
        /// Rebuild each [[built_sources]] tarball from HEAD of
        /// filesystems.configs_repo and compare it with the committed tarball
        /// and the SHA-256 its recipes declare. Exits 1 on drift. Needs `--site`.
        #[arg(long, requires = "site")]
        built_sources: bool,
        /// Write each [[built_sources]] tarball as HEAD's content archives,
        /// and name the recipes whose declared SHA-256 is to change.
        #[arg(long, requires = "site", conflicts_with = "built_sources")]
        write_built_sources: bool,
    },
    /// Print the site file reference: every key, type, default and meaning.
    Schema,
    /// Write a starter site file from a built-in template.
    Init {
        /// Template name; `--list` prints the names.
        #[arg(long, required_unless_present = "list")]
        template: Option<String>,
        /// Print the template names and summaries.
        #[arg(long)]
        list: bool,
        /// Write here; absent or `-` prints on stdout. An existing file is refused.
        #[arg(long)]
        out: Option<PathBuf>,
        /// After writing a file, print next steps on stderr (also when `EB_PIPELINE_INIT_HINTS=1`).
        #[arg(long, env = "EB_PIPELINE_INIT_HINTS", value_parser = clap::builder::BoolishValueParser::new())]
        hints: bool,
    },
    /// Print the resolved configuration of one or all targets.
    Explain {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Target name; all targets when absent.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: Option<String>,
        /// Apply this build type's overrides.
        #[arg(long, env = "EB_PIPELINE_BUILD_TYPE")]
        build_type: Option<String>,
        /// Output format.
        #[arg(long, value_enum, default_value_t = Format::Toml)]
        format: Format,
    },
    /// Print the target names in file order, for a CI matrix or a shell loop.
    Targets {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// `text`: one name per line; `json`: a JSON array on one line.
        #[arg(long, value_enum, default_value_t = TextOrJson::Text)]
        format: TextOrJson,
    },
    /// Print the last runs under the log root, newest first, from their summaries.
    Status {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Only the runs of this target, with only its entry.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: Option<String>,
        /// How many runs.
        #[arg(long, default_value_t = 10, value_parser = clap::value_parser!(u16).range(1..))]
        last: u16,
        /// Keep only nonzero runs and runs without a readable summary.
        #[arg(long)]
        problems_only: bool,
        /// `text`: a line per run and per target; `json`: one JSON document.
        #[arg(long, value_enum, default_value_t = TextOrJson::Text)]
        format: TextOrJson,
    },
    /// Print Prometheus text, or a short JSON status, for one result file.
    Metrics {
        /// Result file written by `run --result`.
        #[arg(long, env = "EB_PIPELINE_RESULT")]
        result: PathBuf,
        /// `prometheus`, the default, or `json`.
        #[arg(long, value_enum, default_value_t = StatusFormat::Prometheus)]
        format: StatusFormat,
    },
    /// Compute phases, launch lines, environments and tool calls without executing.
    Plan {
        #[command(flatten)]
        common: Common,
        /// Write the plan JSON here; `-` or absent prints it on stdout.
        #[arg(long)]
        out: Option<PathBuf>,
        /// Directory written by `stack shard`; expands its units and build lines.
        #[arg(long)]
        shard_plan: Option<PathBuf>,
    },
    /// Execute the plan's phases as subprocesses.
    #[command(after_long_help = exit::TABLE)]
    Run {
        #[command(flatten)]
        common: Common,
        /// Write the result JSON here.
        #[arg(long)]
        result: Option<PathBuf>,
        /// Write the plan computed by this run before starting any phase command.
        #[arg(long)]
        plan_out: Option<PathBuf>,
        /// Atomically write Prometheus metrics here when the run ends.
        ///
        /// Must differ from `--result` and `--resume-result`.
        #[arg(long)]
        metrics_file: Option<PathBuf>,
        /// Directory written by `stack shard`; reuse its units without replanning.
        #[arg(long)]
        shard_plan: Option<PathBuf>,
        /// Print the commands that would run and start nothing.
        #[arg(long, conflicts_with = "resume_result")]
        dry_run: bool,
        /// Ask `eb-stack stack oom` whether any planned package exceeds this node.
        #[arg(long, requires = "node")]
        oom_preflight: bool,
        /// Node size for `--oom-preflight`, as `CORES:MEMORY_MIB[:TARGET]`.
        #[arg(long, requires = "oom_preflight")]
        node: Option<String>,
        /// Append one row per line of the result to this file, as
        /// `EASYCONFIG STATUS[: note]`, whatever the run's status; nothing
        /// when the run wrote no result.
        #[arg(long, requires = "result")]
        summary: Option<PathBuf>,
        /// Continue from this result when its input digest still matches.
        /// Needs `[resume] enabled`.
        #[arg(long, value_name = "FILE")]
        resume_result: Option<PathBuf>,
        /// Before anything starts, check what `install --verify` checks:
        /// every installed program has its pinned SHA-256.
        #[arg(long)]
        verify_install: bool,
        /// Before anything starts, run the checks of `check --licences`.
        #[arg(long)]
        check_licences: bool,
        /// Before anything starts, run the checks of `check --built-sources`.
        #[arg(long)]
        check_built_sources: bool,
    },
    /// Recompute the input record and check its inclusion proof.
    Verify {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Build list file, or an EasyBuild easystack.
        #[arg(
            long,
            env = "EB_PIPELINE_LIST",
            required_unless_present = "recorded_list"
        )]
        list: Option<PathBuf>,
        /// Read the list path recorded in the plan or result.
        #[arg(long)]
        recorded_list: bool,
        /// Target name.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: String,
        /// Build type name: the site file is read as `plan` read it, with
        /// `[build_types.NAME]` applied.
        #[arg(long, env = "EB_PIPELINE_BUILD_TYPE")]
        build_type: String,
        /// Plan or result JSON that holds `input_attestation`.
        #[arg(long)]
        from: PathBuf,
    },
    /// Rebuild the recorded installs an EESSI change reaches, in dependency order.
    #[command(after_long_help = WATCH_EXIT)]
    Watch {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Target name.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: String,
        /// Build type of the rebuild (selects per-build-type overrides).
        #[arg(long, env = "EB_PIPELINE_BUILD_TYPE")]
        build_type: String,
        /// Run label of the rebuild. Default: the log stamp.
        #[arg(long, env = "EB_PIPELINE_RUN_ID")]
        run_id: Option<String>,
        /// Timestamp directory of the rebuild under the log root, as for
        /// `run`. Default: the current UTC time.
        #[arg(long, env = "EB_PIPELINE_LOG_STAMP")]
        log_stamp: Option<String>,
        /// Print the plan and rebuild nothing.
        #[arg(long)]
        dry_run: bool,
        /// Record every install in the target's module tree against the EESSI
        /// loaded now, in place of the record, and rebuild nothing.
        #[arg(long)]
        adopt: bool,
        /// Write the plan JSON here.
        #[arg(long)]
        plan_out: Option<PathBuf>,
        /// Write the rebuild's result JSON here.
        #[arg(long)]
        result: Option<PathBuf>,
    },
    /// Run eb-stack vulnerability checks and collect rebuild lists.
    Audit {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Target name.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: String,
        /// Vulnerability scanner CSV for `eb-stack rebuild-set --findings`.
        #[arg(long, required_unless_present = "cve", conflicts_with = "cve")]
        findings: Option<PathBuf>,
        /// CVE id to audit. Repeat for multiple advisories.
        #[arg(long, required_unless_present = "findings")]
        cve: Vec<String>,
        /// Exit non-zero when eb-stack reports backport items.
        #[arg(long)]
        strict: bool,
        /// Output directory for audit artifacts and copied rebuild lists.
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Publish or verify signed relocatable software closures via eb-local and eb-stack ledger.
    Closure {
        #[command(subcommand)]
        command: ClosureCmd,
    },
    /// Install the release binaries the site file pins, or verify them
    Install {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Download and write nothing: exit 0 when every installed program
        /// has its pinned SHA-256, 1 otherwise.
        #[arg(long)]
        verify: bool,
        /// Only this tool of `[[install.tools]]`; repeat for more. Default:
        /// every tool.
        #[arg(long = "tool", value_name = "NAME")]
        tools: Vec<String>,
    },
    /// Generate shell completion scripts from the clap command definition.
    #[command(hide = true)]
    Completions {
        /// Target shell.
        #[arg(long, value_enum)]
        shell: CompletionShell,
        /// Output directory.
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Generate a section 1 man page from the clap command definition.
    #[command(hide = true)]
    Man {
        /// Output directory.
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// The admission anchor's batch program: waits until the job is
    /// cancelled. `run` writes it as the `#!` line of the anchor's script.
    #[command(hide = true)]
    AnchorHold {
        /// The batch script the kernel names; not read.
        script: Option<PathBuf>,
    },
    /// The steps a planned command runs on its node before the command
    /// itself; eb-pipeline writes these into the commands it plans.
    #[command(hide = true)]
    Exec {
        #[command(subcommand)]
        step: ExecCmd,
    },
    /// Execute a grouped prelude batch spec inside a single scheduler allocation.
    #[command(hide = true)]
    RunBatch {
        /// JSON batch specification written by `eb-pipeline run`.
        #[arg(long)]
        spec: PathBuf,
        /// Destination path for the atomic JSON batch report.
        #[arg(long)]
        report: PathBuf,
    },
}

#[derive(Subcommand)]
enum ExecCmd {
    /// A staged rebuild when this node has the line's module file, else plain eb.
    Rebuild {
        /// The module file without `.lua`.
        #[arg(long)]
        module: PathBuf,
        /// File that gets `staged` or `plain`.
        #[arg(long)]
        mode_file: PathBuf,
        /// `--module` is `Name/version`, and the software and module trees
        /// are the ones EasyBuild installs into once the modules are loaded:
        /// EASYBUILD_INSTALLPATH_SOFTWARE and _MODULES, else `software` and
        /// `modules` under EASYBUILD_INSTALLPATH.
        #[arg(long)]
        roots_from_env: bool,
        /// How many words after `--` are the eb-staged-rebuild command; the rest is plain eb.
        #[arg(long)]
        staged: usize,
        /// The eb-staged-rebuild command, then the plain command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Resolve and check the job's directory, then run the command.
    JobDir {
        /// Use a workspace of its own for a requeued job.
        #[arg(long)]
        resume: bool,
        /// The command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Give a bare easybuild-easyconfigs repository the commits a list's
    /// `--from-commit` lines pin, then run the command.
    CommitPins {
        /// The git program, by absolute path.
        #[arg(long)]
        git: PathBuf,
        /// The bare repository.
        #[arg(long)]
        repo: PathBuf,
        /// Where to clone it from, and fetch a commit from first.
        #[arg(long)]
        url: String,
        /// Where to fetch a commit from that `--url` does not have.
        #[arg(long = "fallback-url")]
        fallbacks: Vec<String>,
        /// The branch a new clone takes.
        #[arg(long)]
        branch: String,
        /// The build list.
        #[arg(long)]
        list: PathBuf,
        /// The command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Add the installed module trees and robot paths of this environment
    /// to a `stack shard` command, then run it.
    ShardPaths {
        /// Pattern for the MODULEPATH entries that are installed trees.
        #[arg(long = "modulepath-match")]
        matches: Vec<String>,
        /// Installed module tree, with `${NAME}` taken from the environment.
        #[arg(long = "module-dir")]
        templates: Vec<String>,
        /// Add the robot paths `eb --show-config` gives as `--easyconfigs`.
        #[arg(long)]
        robot_paths: bool,
        /// Add them as `--build-robot-path` too.
        #[arg(long, requires = "robot_paths")]
        build_robot_paths: bool,
        /// The command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Apply the site's licence permissions to what one line installed.
    LicenceApply {
        /// The easyconfig as the line names it.
        #[arg(long)]
        easyconfig: String,
        /// The easyconfig `eb` ran, when it is a file.
        #[arg(long)]
        recipe: Option<PathBuf>,
        /// The line's build status.
        #[arg(long)]
        status: String,
        /// An option of the line `eb` ran.
        #[arg(long = "line-option", allow_hyphen_values = true)]
        options: Vec<String>,
        /// The line's log directory.
        #[arg(long)]
        log_dir: PathBuf,
        /// The line's log stem.
        #[arg(long)]
        stem: String,
        /// A licensed package.
        #[arg(long)]
        licensed: Vec<String>,
        /// NAME=GROUP:GID of a package with a group.
        #[arg(long)]
        group: Vec<String>,
        /// NAME=VERSION, the version from which NAME enforces its own licence.
        #[arg(long)]
        below: Vec<String>,
        /// Look the recipe up on the robot paths `eb --show-config` gives.
        #[arg(long)]
        robot_paths_from_eb: bool,
    },
    /// Run a target's `[caches] command` as `run` runs it after a clean
    /// build: in the target's cache allocation, with its module wrapper and
    /// environment. A site with caches off, or a target with no cache
    /// entry, exits 0.
    Cache {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Target name.
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: String,
        /// Apply this build type's overrides.
        #[arg(long)]
        build_type: Option<String>,
        /// Run id the command sees as EB_PIPELINE_RUN_ID.
        #[arg(long)]
        run_id: String,
        /// File the command's output goes to.
        #[arg(long)]
        log: PathBuf,
    },
    /// Load the site's modules through Lmod, then run the command.
    Modules {
        /// The command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Create DIR and print its physical path as this node resolves it.
    LogDir {
        /// The directory, an absolute path.
        dir: PathBuf,
    },
    /// Remove the `*.lock` entries of $EASYBUILD_INSTALLPATH_SOFTWARE/.locks,
    /// the EasyBuild installation locks an earlier run left, unless a build
    /// job that may hold them is alive.
    ClearLocks {
        /// The target's site prefix: also remove the `*.lock` entries of the
        /// software trees under PREFIX/versions/*/software/linux.
        #[arg(long)]
        site_prefix: Option<PathBuf>,
        /// Absolute path of Slurm's squeue, asked for this user's live jobs.
        #[arg(long, required = true)]
        squeue: PathBuf,
        /// Name of a build job of this target, as scheduler.job_name_template
        /// renders it; while a job of this user with this name runs, every
        /// lock stays. Repeat for more.
        #[arg(long = "job-name", required = true)]
        job_names: Vec<String>,
    },
    /// Empty $EASYBUILD_INSTALLPATH_MODULES and $EASYBUILD_INSTALLPATH_SOFTWARE
    /// before a regression build; dot-entries stay.
    CleanTrees,
    /// Run one job script in a disposable KVM guest as this user.
    Kvm {
        /// Pinned QEMU helper directory (KB_RUNTIME_ROOT when absent).
        #[arg(long)]
        runtime_root: Option<PathBuf>,
        /// SHA-256 of the admitted context receipt, lowercase hex.
        #[arg(long, default_value = "")]
        receipt_digest: String,
        /// Guest root filesystem, exported read-only.
        #[arg(long, default_value = "/")]
        root: PathBuf,
        /// Extra read-only share at the same absolute path.
        #[arg(long)]
        ro: Vec<PathBuf>,
        /// Writable share at the same absolute path.
        #[arg(long)]
        rw: Vec<PathBuf>,
        /// vCPUs.
        #[arg(long, default_value_t = 4)]
        cpus: u32,
        /// Guest RAM, MiB.
        #[arg(long, default_value_t = 8192)]
        mem: u64,
        /// QEMU -cpu string; must contain ,enforce (KB_CPU, else the Ice Lake candidate).
        #[arg(long)]
        cpu: Option<String>,
        /// HOME inside the guest; the first --rw share when absent.
        #[arg(long)]
        home: Option<PathBuf>,
        /// Working directory inside the guest; HOME when absent.
        #[arg(long)]
        cwd: Option<PathBuf>,
        /// Host directory for console.log, status and the virtiofsd logs.
        #[arg(long)]
        logdir: Option<PathBuf>,
        /// Stop the guest after SEC seconds.
        #[arg(long)]
        timeout: Option<u64>,
        /// The site architecture root, kb.arch; a physical directory.
        #[arg(long)]
        site_arch: Option<PathBuf>,
        /// The guest's identity files, kb.identity.
        #[arg(long)]
        identity: Option<PathBuf>,
        /// The KVM device.
        #[arg(long, default_value = "/dev/kvm")]
        kvm_device: PathBuf,
        /// Debug: an interactive guest shell instead of the job.
        #[arg(long)]
        shell: bool,
        /// A static eb-pipeline that becomes the guest's PID 1; the job is
        /// then a guest job spec (JSON) and no shell runs in the guest.
        #[arg(long)]
        guest_init: Option<PathBuf>,
        /// A link in the guest's view directory, LINK=TARGET (with --guest-init).
        #[arg(long, value_name = "LINK=TARGET")]
        guest_link: Vec<String>,
        /// The job script, or the guest job spec with --guest-init.
        job: Option<PathBuf>,
    },
    /// Run a guest job spec (JSON): its checks, directories and working
    /// directory, then its program in place of this process.
    GuestJob {
        /// The job spec.
        spec: PathBuf,
    },
    /// eb-staged-rebuild's preparation program: with `--gid`, the staged
    /// trees and prepared module files of CONTEXT get the group and lose
    /// every permission of others before the swap.
    StagedPrepare {
        /// The numeric group of the line's licence; none changes nothing.
        #[arg(long)]
        gid: Option<u32>,
        /// The run's prepare-context.json.
        context: PathBuf,
    },
    /// Move a checkout to its remote branch with `git fetch origin` and
    /// `git reset --keep @{upstream}`, then set the permissions MODES names
    /// on its top-level entries, without following a link.
    UpdateCheckout {
        /// git, by absolute path.
        #[arg(long)]
        git: PathBuf,
        /// The checkout, by absolute path.
        #[arg(long)]
        repo: PathBuf,
        /// The branch to check out first.
        #[arg(long)]
        branch: Option<String>,
        /// The permission pass that follows the update.
        #[arg(long, value_enum)]
        modes: eb_pipeline::checkout::Modes,
    },
    /// Name the lines of LIST that force a reinstall (`-f`, `--force`) with
    /// the commit and author `git blame` records for each; with `--sendmail`,
    /// remind each author to remove the flag once the install is done.
    ForceFlags {
        /// git, by absolute path.
        #[arg(long)]
        git: PathBuf,
        /// sendmail, by absolute path; without it nothing is sent.
        #[arg(long)]
        sendmail: Option<PathBuf>,
        /// The checkout that holds LIST.
        #[arg(long)]
        repo: PathBuf,
        /// The build list.
        list: PathBuf,
    },
    /// Check the private home the host selected for a guest job and record
    /// the check in VERIFIED (status 120 when it does not hold).
    GuestHome {
        /// The host's selection (JSON).
        selected: PathBuf,
        /// Where the verified record goes.
        verified: PathBuf,
    },
    /// The admission receipt of a guest phase: `freeze RECEIPT CONTEXT`,
    /// `check|verify RECEIPT CMDLINE CONTEXT`, or `check-running RECEIPT
    /// CMDLINE CONTEXT LIST FOOTPRINT ARGV...` (status 2 on a refusal).
    Receipt {
        /// The operation and its arguments.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        args: Vec<String>,
    },
    /// Run a site's cache finaliser as `[caches] finalize` describes it:
    /// modules through Lmod, then the pinned configuration's private copy.
    CacheFinalize {
        /// The finaliser and its arguments.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
    /// Write the environment to FILE, NUL-separated.
    EnvDump {
        /// Output file.
        file: PathBuf,
    },
    /// Run the command with its standard output in FILE.
    Capture {
        /// Output file.
        file: PathBuf,
        /// The command.
        #[arg(last = true, required = true)]
        argv: Vec<String>,
    },
}

fn cmd_exec(step: &ExecCmd) -> i32 {
    use eb_pipeline::exec;
    match step {
        ExecCmd::Rebuild {
            module,
            mode_file,
            roots_from_env,
            staged,
            argv,
        } => {
            if *staged > argv.len() {
                eprintln!(
                    "eb-pipeline: exec rebuild: --staged {staged} is more than the {} words given",
                    argv.len()
                );
                return exec::SOFTWARE;
            }
            let (s, plain) = argv.split_at(*staged);
            exec::rebuild(module, *roots_from_env, mode_file, s, plain)
        }
        ExecCmd::JobDir { resume, argv } => exec::job_dir(*resume, argv),
        ExecCmd::CommitPins {
            git,
            repo,
            url,
            fallbacks,
            branch,
            list,
            argv,
        } => exec::commit_pins_step(git, repo, url, fallbacks, branch, list, argv),
        ExecCmd::ShardPaths {
            matches,
            templates,
            robot_paths,
            build_robot_paths,
            argv,
        } => exec::shard_paths(matches, templates, *robot_paths, *build_robot_paths, argv),
        ExecCmd::LicenceApply {
            easyconfig,
            recipe,
            status,
            options,
            log_dir,
            stem,
            licensed,
            group,
            below,
            robot_paths_from_eb,
        } => eb_pipeline::licence::step(&eb_pipeline::licence::StepArgs {
            easyconfig: easyconfig.clone(),
            recipe: recipe.clone(),
            status: status.clone(),
            options: options.clone(),
            log_dir: log_dir.clone(),
            stem: stem.clone(),
            licensed: licensed.clone(),
            groups: group.clone(),
            below: below.clone(),
            robot_paths_from_eb: *robot_paths_from_eb,
        }),
        ExecCmd::Cache {
            site,
            target,
            build_type,
            run_id,
            log: out,
        } => exec_cache(site, target, build_type.as_deref(), run_id, out).unwrap_or_else(|f| {
            log("ERROR", "caches", target, &f.msg);
            f.code
        }),
        ExecCmd::Modules { argv } => exec::modules(argv),
        ExecCmd::LogDir { dir } => exec::log_dir(dir),
        ExecCmd::ClearLocks {
            site_prefix,
            squeue,
            job_names,
        } => exec::clear_locks(
            site_prefix.as_deref(),
            &exec::BuildJobs {
                squeue,
                names: job_names,
            },
        ),
        ExecCmd::CleanTrees => exec::clean_trees(),
        ExecCmd::Kvm {
            runtime_root,
            receipt_digest,
            root,
            ro,
            rw,
            cpus,
            mem,
            cpu,
            home,
            cwd,
            logdir,
            timeout,
            site_arch,
            identity,
            kvm_device,
            shell,
            guest_init,
            guest_link,
            job,
        } => eb_pipeline::kvm::run(&eb_pipeline::kvm::KvmJob {
            runtime_root: runtime_root.clone(),
            receipt_digest: receipt_digest.clone(),
            root: root.clone(),
            ro: ro.clone(),
            rw: rw.clone(),
            cpus: *cpus,
            mem: *mem,
            cpu: cpu.clone(),
            home: home.clone(),
            cwd: cwd.clone(),
            logdir: logdir.clone(),
            timeout: *timeout,
            shell: *shell,
            site_arch: site_arch.clone(),
            identity: identity.clone(),
            kvm_device: kvm_device.clone(),
            guest_init: guest_init.clone(),
            guest_links: guest_link.clone(),
            job: job.clone(),
        }),
        ExecCmd::GuestJob { spec } => eb_pipeline::guest::guest_job(spec),
        ExecCmd::GuestHome { selected, verified } => {
            eb_pipeline::guest::guest_home(selected, verified)
        }
        ExecCmd::Receipt { args } => eb_pipeline::receipt::main(args),
        ExecCmd::StagedPrepare { gid, context } => eb_pipeline::staged_prepare::main(*gid, context),
        ExecCmd::UpdateCheckout {
            git,
            repo,
            branch,
            modes,
        } => eb_pipeline::checkout::main(git, repo, branch.as_deref(), *modes),
        ExecCmd::ForceFlags {
            git,
            sendmail,
            repo,
            list,
        } => eb_pipeline::force_flags::main(git, sendmail.as_deref(), repo, list),
        ExecCmd::CacheFinalize { argv } => exec::cache_finalize(argv),
        ExecCmd::EnvDump { file } => exec::env_dump(file),
        ExecCmd::Capture { file, argv } => exec::capture(file, argv),
    }
}

/// `exec cache`: the target's cache command, as `run` starts it.
fn exec_cache(
    site_path: &Path,
    target: &str,
    build_type: Option<&str>,
    run_id: &str,
    out: &Path,
) -> Result<i32, Fail> {
    validate_option_values(&[("--build-type", build_type), ("--run-id", Some(run_id))])?;
    let s = load_valid(site_path, None, build_type)?;
    let t = s.target(target)?;
    let scope = Scope {
        site: &s,
        site_file: site_file(site_path),
        target: t,
        build_type,
        run_id: run_id.to_string(),
        log_stamp: timestamp_id(),
    };
    let p = Planner::new(scope, String::new());
    let Some(cmd) = p.cache_cmd()? else {
        log("INFO", "caches", target, "no cache command for this target");
        return Ok(exit::OK);
    };
    log("INFO", "caches", target, "start");
    let code =
        eb_pipeline::run::exec_logged(&cmd, &p.scope.env(), &p.scope.eessi_unset_env(), out)?;
    if code == 0 {
        log("INFO", "caches", target, "ok");
    } else {
        log(
            "ERROR",
            "caches",
            target,
            &format!("cache command exited {code}"),
        );
    }
    Ok(code)
}

#[derive(Subcommand)]
enum ClosureCmd {
    /// Export, optionally sign, and record a software closure in the stack ledger.
    Publish {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Optional target name from [[targets]].
        #[arg(long, env = "EB_PIPELINE_TARGET")]
        target: Option<String>,
        /// Output archive path (.tar.zst, .tar.gz, or .tar).
        #[arg(long, short = 'o')]
        out: PathBuf,
        /// Override EB_LOCAL_PREFIX for the export.
        #[arg(long)]
        prefix: Option<PathBuf>,
        /// CPU microarchitecture target passed to `eb-local closure export --target`.
        #[arg(long)]
        cpu_target: Option<String>,
        /// Recipient inventory JSON passed to `eb-local closure export --have`.
        #[arg(long)]
        have: Option<PathBuf>,
        /// Archive format override: tar.zst, tar.gz, or tar.
        #[arg(long)]
        format: Option<String>,
        /// OpenSSH Ed25519 private key override passed to `eb-local closure export --sign`.
        #[arg(long)]
        sign_key: Option<PathBuf>,
        /// Signed restricted-export grant passed to `eb-local closure export --grant`.
        #[arg(long)]
        grant: Option<PathBuf>,
        /// Include cached EasyBuild sources in the archive.
        #[arg(long)]
        include_sources: bool,
        /// Include secret-scrubbed EasyBuild build logs in the archive.
        #[arg(long)]
        include_logs: bool,
        /// Print the publish receipt as JSON on stdout.
        #[arg(long)]
        json: bool,
        /// Root modules (NAME/VERSION) to export into the closure.
        #[arg(required = true)]
        modules: Vec<String>,
    },
    /// Verify a closure archive against configured OpenSSH signers and ledger public key.
    Verify {
        /// Site file.
        #[arg(long, env = "EB_PIPELINE_SITE")]
        site: PathBuf,
        /// Detached OpenSSH SSHSIG file (defaults to <archive>.sig when present).
        #[arg(long)]
        sig: Option<PathBuf>,
        /// OpenSSH allowed_signers file (overrides [closure].allowed_signers).
        #[arg(long)]
        allowed_signers: Option<PathBuf>,
        /// Detached eb-stack ledger proof JSON (defaults to <archive>.ledger-proof.json when present).
        #[arg(long)]
        ledger_proof: Option<PathBuf>,
        /// Ed25519 ledger public key file (overrides [closure].ledger_pubkey).
        #[arg(long)]
        ledger_pubkey: Option<PathBuf>,
        /// Emit `eb-local closure verify --json` output on stdout.
        #[arg(long)]
        json: bool,
        /// Closure archive path to verify.
        archive: PathBuf,
    },
}

#[derive(Args)]
struct Common {
    /// Site file.
    #[arg(long, env = "EB_PIPELINE_SITE")]
    site: PathBuf,
    /// Build list file: one `Name-version-toolchain.eb [eb options]` per line,
    /// or an EasyBuild easystack, a `.yml` or `.yaml` file.
    #[arg(
        long,
        env = "EB_PIPELINE_LIST",
        required_unless_present = "package_plan",
        conflicts_with = "package_plan"
    )]
    list: Option<PathBuf>,
    /// Directory written by `eb-stack package plan`; builds its emitted recipes.
    #[arg(
        long,
        env = "EB_PIPELINE_PACKAGE_PLAN",
        required_unless_present = "list",
        conflicts_with = "list"
    )]
    package_plan: Option<PathBuf>,
    /// Run ecosystem-native checks after a package-plan build.
    #[arg(long, requires = "package_plan")]
    verify_package_plan: bool,
    /// Target name.
    #[arg(long, env = "EB_PIPELINE_TARGET")]
    target: String,
    /// Build type name (selects per-build-type overrides).
    #[arg(long, env = "EB_PIPELINE_BUILD_TYPE")]
    build_type: String,
    /// Run label recorded in the result and passed to tools; a staged rebuild
    /// line passes `<run-id>-<easyconfig stem>`. Default: the log stamp for
    /// `run`, `<run-id>` for `plan`.
    #[arg(long, env = "EB_PIPELINE_RUN_ID")]
    run_id: Option<String>,
    /// Timestamp directory under the log root: a UTC time as
    /// `YYYYMMDD_HHMMSS`, the name `eb-keep-logs rotate` ages. Default: the
    /// current UTC time, taken once per run; `<log-stamp>` for `plan`.
    #[arg(long, env = "EB_PIPELINE_LOG_STAMP")]
    log_stamp: Option<String>,
    /// Build a checksum-indexed bundle of prefetched and configured assets.
    #[arg(long)]
    offline_bundle: Option<PathBuf>,
    /// Run phases after source prefetch through sources.offline_wrapper.
    #[arg(long, requires = "offline_bundle")]
    require_offline: bool,
    /// Add `-f` to each line that starts with this easyconfig file name;
    /// `run` builds a copy of the list. Repeat for more names.
    #[arg(long = "force", value_name = "EASYCONFIG")]
    force: Vec<String>,
}

#[derive(Clone, Copy, ValueEnum)]
enum Format {
    Toml,
    Json,
}

#[derive(Clone, Copy, ValueEnum)]
enum TextOrJson {
    Text,
    Json,
}

/// What `metrics` prints.
#[derive(Clone, Copy, ValueEnum)]
enum StatusFormat {
    Prometheus,
    Json,
}

#[derive(Clone, Copy, ValueEnum)]
enum CompletionShell {
    Bash,
    Zsh,
    Fish,
}

fn to_sorted<T: Serialize>(v: &T) -> serde_json::Value {
    serde_json::to_value(v).expect("serializable")
}

fn write_stdout_text(text: &str) -> Result<(), Fail> {
    util::write_stdout_checked(text.as_bytes()).map_err(|e| Fail::new(exit::FAILED, e))
}

fn write_stderr_text(text: &str) -> Result<(), Fail> {
    use std::io::Write;
    std::io::stderr()
        .lock()
        .write_all(text.as_bytes())
        .map_err(|e| Fail::new(exit::FAILED, format!("cannot write stderr: {e}")))
}

fn write_json(v: &serde_json::Value, path: Option<&Path>) -> Result<(), Fail> {
    let text = serde_json::to_string_pretty(v).expect("serializable") + "\n";
    match path {
        Some(p) if p != Path::new("-") => util::write_atomic(p, text.as_bytes())
            .map_err(|e| Fail::new(exit::FAILED, format!("cannot write {}: {e}", p.display()))),
        _ => write_stdout_text(&text),
    }
}

fn load_valid(
    path: &Path,
    lists_dir: Option<&Path>,
    build_type: Option<&str>,
) -> Result<schema::Site, Fail> {
    let s = site::load_for(path, build_type)?;
    let errs = site::validate(&s, lists_dir);
    if errs.is_empty() {
        Ok(s)
    } else {
        for e in &errs {
            log("ERROR", "check", &s.site.name, e);
        }
        Err(Fail::usage(format!(
            "{} problem(s) in the site file",
            errs.len()
        )))
    }
}

/// The site file as the commands of a run get it in `EB_PIPELINE_SITE`:
/// its physical path, so that it names the same file from any directory and
/// from any node. A path through a link that resolves per node, such as a
/// node-local scratch link, would name another file, or none, on the node a
/// phase runs on. A file that cannot be resolved keeps its absolute path.
fn site_file(path: &Path) -> Option<String> {
    std::fs::canonicalize(path)
        .or_else(|_| std::path::absolute(path))
        .ok()
        .and_then(|p| p.to_str().map(str::to_string))
}

/// `filesystems.log_root` by its physical path, when it exists. The run
/// writes into the log directory where it runs and hands paths in it (the
/// selected list, the shard plans) to phases on other nodes, which resolve a
/// link in the root on their own: a root under a node-local link names
/// another tree there. A root that does not exist yet is left as written.
fn physical_log_root(s: &mut schema::Site) {
    let written = s.filesystems.log_root.clone();
    let Ok(physical) = std::fs::canonicalize(&written) else {
        return;
    };
    let Some(physical) = physical.to_str() else {
        return;
    };
    if physical != written.trim_end_matches('/') {
        log(
            "INFO",
            "site",
            &s.site.name,
            &format!("filesystems.log_root {written} is {physical} on this host"),
        );
        s.filesystems.log_root = physical.to_string();
    }
}

struct OptInChecks<'a> {
    from_commit: Option<(&'a Path, from_commit::Options<'a>)>,
    gap: &'a eb_pipeline::gap::GapArgs,
    licences: bool,
    installed: Option<&'a [PathBuf]>,
    /// `Some(write)` with `--built-sources` or `--write-built-sources`.
    built_sources: Option<bool>,
}

/// `check --built-sources`: each built source tarball against `HEAD`.
fn check_built_sources(s: &schema::Site, write: bool) -> Result<i32, Fail> {
    let name = &s.site.name;
    let Some(repo) = s.filesystems.configs_repo.as_deref() else {
        return Err(Fail::usage(
            "--built-sources: filesystems.configs_repo names no recipe repository",
        ));
    };
    if s.built_sources.is_empty() {
        return Err(Fail::usage(
            "--built-sources: the site file has no [[built_sources]]",
        ));
    }
    let mut code = exit::OK;
    for b in &s.built_sources {
        let o = eb_pipeline::built_source::run(b, Path::new(repo), write)
            .map_err(|e| Fail::new(exit::FAILED, format!("built source {}: {e}", b.tarball)))?;
        for n in &o.notes {
            log("INFO", "built-sources", name, n);
        }
        for p in &o.problems {
            log("ERROR", "built-sources", name, p);
        }
        if o.problems.is_empty() {
            log(
                "INFO",
                "built-sources",
                name,
                &format!("{}: HEAD's {} archives to {}", b.tarball, b.tree, o.digest),
            );
        } else {
            code = exit::FAILED;
        }
    }
    Ok(code)
}

/// `check --licences`: the easyconfigs of the site's recipe repository
/// against its `[licences]`, as the licence step decides for each.
/// The site's `[licences]` as the licence step reads it.
fn licence_config(l: &schema::Licences) -> eb_pipeline::licence::Config {
    use eb_pipeline::licence;
    let mut licensed: Vec<String> = l.groups.keys().cloned().collect();
    if let Some(r) = &l.required {
        licensed.extend(r.software.iter().cloned());
    }
    licence::Config {
        licensed,
        groups: l
            .groups
            .iter()
            .map(|(n, g)| {
                (
                    n.clone(),
                    licence::Group {
                        name: g.clone(),
                        gid: l.gids.get(g).copied().unwrap_or(0),
                    },
                )
            })
            .collect(),
        below: l.below_version.clone(),
    }
}

fn check_licence_recipes(s: &schema::Site) -> Result<i32, Fail> {
    use eb_pipeline::licence;
    let name = &s.site.name;
    let Some(l) = s.licences.as_ref().filter(|l| l.enabled) else {
        return Err(Fail::usage(
            "--licences: the site file has no enabled [licences] table",
        ));
    };
    let Some(repo) = s.filesystems.configs_repo.as_deref() else {
        return Err(Fail::usage(
            "--licences: filesystems.configs_repo names no recipe repository",
        ));
    };
    let cfg = licence_config(l);
    let r = licence::check_recipes(&cfg, &l.exempt, Path::new(repo))
        .map_err(|e| Fail::new(exit::FAILED, format!("--licences: cannot read {repo}: {e}")))?;
    for n in &r.notes {
        log("INFO", "licences", name, n);
    }
    for p in &r.problems {
        log("ERROR", "licences", name, p);
    }
    if !r.problems.is_empty() {
        log(
            "ERROR",
            "licences",
            name,
            &format!(
                "{} licence-enforcement problem(s): below its threshold a licensed installation needs a group, at or above it the key check, and nothing may have neither",
                r.problems.len()
            ),
        );
        return Ok(exit::FAILED);
    }
    log(
        "INFO",
        "licences",
        name,
        &format!(
            "{} group-managed and {} self-enforcing easyconfigs, all covered",
            r.restricted, r.exempt
        ),
    );
    Ok(exit::OK)
}

/// `check --installed`: the software trees against the site's `[licences]`.
fn check_licence_installed(s: &schema::Site, roots: &[PathBuf]) -> Result<i32, Fail> {
    use eb_pipeline::licence;
    let name = &s.site.name;
    let Some(l) = s.licences.as_ref().filter(|l| l.enabled) else {
        return Err(Fail::usage(
            "--installed: the site file has no enabled [licences] table",
        ));
    };
    let roots: Vec<PathBuf> = if roots.is_empty() {
        l.audit_roots
            .iter()
            .flat_map(|p| licence::expand_root(p))
            .collect()
    } else {
        roots.to_vec()
    };
    if roots.is_empty() {
        return Err(Fail::usage(
            "--installed: no software tree named, and licences.audit_roots matches none",
        ));
    }
    if let Some((p, g)) = l.groups.iter().find(|(_, g)| !l.gids.contains_key(*g)) {
        return Err(Fail::usage(format!(
            "--installed: licences.gids has no id for group `{g}` of `{p}`; the check compares numeric group ids and reads no group database"
        )));
    }
    let names = l.gids.iter().map(|(g, id)| (*id, g.clone())).collect();
    let r = licence::check_installed(&licence_config(l), &l.evidence, &names, &roots);
    for o in &r.ok {
        log("INFO", "licences", name, &format!("ok {o}"));
    }
    for n in &r.notes {
        log("INFO", "licences", name, n);
    }
    for p in &r.problems {
        log("ERROR", "licences", name, p);
    }
    if !r.problems.is_empty() {
        log(
            "ERROR",
            "licences",
            name,
            &format!(
                "{} problem(s) across {} installation(s) of licensed software: fix a group problem with chgrp -R and chmod -R o-rwx as the tree's owner, a logs problem with chmod -R o-rwx; never restrict an exempt installation reported as enforcing its own licence",
                r.problems.len(),
                r.checked
            ),
        );
        return Ok(exit::FAILED);
    }
    log(
        "INFO",
        "licences",
        name,
        &format!(
            "{} installation(s) of licensed software, all as configured",
            r.checked
        ),
    );
    Ok(exit::OK)
}

fn cmd_check(
    site_path: Option<&Path>,
    lists_dir: Option<&Path>,
    probe: bool,
    list: Option<&Path>,
    target: Option<&str>,
    stack_checks: &[stack_checks::StackCheck],
    opt_in: OptInChecks<'_>,
) -> Result<i32, Fail> {
    validate_option_values(&[("--generation", opt_in.gap.generation.as_deref())])?;
    if let Some((_, opts)) = &opt_in.from_commit {
        validate_option_values(&[("--easybuild-version", opts.easybuild_version)])?;
    }
    let site = match site_path {
        Some(path) => {
            let s = load_valid(path, lists_dir, None)?;
            // Each build type is the file as its runs read it.
            for name in s.build_types.keys() {
                load_valid(path, lists_dir, Some(name))?;
            }
            Some(s)
        }
        None if opt_in.from_commit.is_none() || !stack_checks.is_empty() => {
            return Err(Fail::usage(
                "pass --site or --check-from-commit with --list",
            ));
        }
        None => None,
    };
    let mut code = exit::OK;
    if let Some(s) = &site {
        let m = &s.modules;
        if let Some(first) = m
            .init
            .first()
            .filter(|f| m.unuse_path && !f.starts_with('/'))
        {
            log(
                "WARN",
                "check",
                &s.site.name,
                &format!(
                    "modules.unuse_path clears MODULEPATH before the purge, so `{first}` has no path to load from; load it by absolute path or drop unuse_path"
                ),
            );
        }
        if let Some(a) = s.admission_on() {
            if a.required && (!a.observes_quota() || a.reservations.is_none()) {
                log(
                    "WARN",
                    "check",
                    &s.site.name,
                    "admission.required is set without a quota source (quota_gpfs or quota_json) and reservations; `run` will refuse with exit 78",
                );
            }
            if a.live_jobs_user.is_none() && a.observes_quota() && a.reservations.is_some() {
                log(
                    "WARN",
                    "check",
                    &s.site.name,
                    "admission.live_jobs_user is unset; stack admit then counts every other job's reservation, including those of jobs that ended without removing theirs",
                );
            }
        }
        if probe {
            for p in eb_pipeline::host::local_problems(
                s,
                &|k| std::env::var(k).ok(),
                &eb_pipeline::host::on_path,
            ) {
                log("WARN", "check", &s.site.name, &p);
            }
            if let Some(p) = eb_pipeline::host::eb_problem(s) {
                log("WARN", "check", &s.site.name, &p);
            }
            tools::check_versions(s, true)?;
        }
        if !stack_checks.is_empty() {
            stack_checks::run(
                s,
                list.expect("clap requires --list with --stack-checks"),
                target,
                stack_checks,
            )?;
        }
        eb_pipeline::gap::run(s, opt_in.gap)?;
        log("INFO", "check", &s.site.name, "site file is valid");
        if opt_in.licences {
            code = check_licence_recipes(s)?;
        }
        if let Some(write) = opt_in.built_sources {
            let c = check_built_sources(s, write)?;
            if c != exit::OK {
                code = c;
            }
        }
        if let Some(roots) = opt_in.installed {
            let c = check_licence_installed(s, roots)?;
            if c != exit::OK {
                code = c;
            }
        }
    }
    if let Some((list, opts)) = opt_in.from_commit {
        let fc = from_commit::run(site.as_ref(), list, &opts)?;
        if fc != exit::OK {
            code = fc;
        }
    }
    Ok(code)
}

fn cmd_explain(
    site_path: &Path,
    target: Option<&str>,
    build_type: Option<&str>,
    format: Format,
) -> Result<i32, Fail> {
    validate_option_values(&[("--build-type", build_type)])?;
    let s = load_valid(site_path, None, build_type)?;
    let v = explain(&s, site_file(site_path).as_deref(), target, build_type)?;
    match format {
        Format::Json => write_json(&v, None)?,
        Format::Toml => {
            let rendered = toml::to_string_pretty(&v)
                .map_err(|e| Fail::new(exit::FAILED, format!("cannot render TOML: {e}")))?;
            write_stdout_text(&rendered)?;
        }
    }
    Ok(exit::OK)
}

/// `run --verify-install --check-licences --check-built-sources`: the checks
/// a run needs to pass before it starts anything. `None` when they pass, else
/// the refusal status, 78, whatever the check reported.
fn run_gates(
    site: &Path,
    verify_install: bool,
    licences: bool,
    built_sources: bool,
) -> Option<i32> {
    let refuse = |name: &str, r: Result<i32, Fail>| -> Option<i32> {
        let why = match r {
            Ok(c) if c == exit::OK => return None,
            Ok(c) => format!("{name} exited {c}"),
            Err(f) => {
                log("ERROR", "main", "-", &f.msg);
                format!("{name} failed")
            }
        };
        log("ERROR", "run", "-", &format!("{why}; the run is refused"));
        Some(exit::REFUSED)
    };
    if verify_install {
        if let Some(c) = refuse("install --verify", cmd_install(site, true, &[])) {
            return Some(c);
        }
    }
    if !(licences || built_sources) {
        return None;
    }
    let gap = eb_pipeline::gap::GapArgs::default();
    let checked = cmd_check(
        Some(site),
        None,
        false,
        None,
        None,
        &[],
        OptInChecks {
            from_commit: None,
            gap: &gap,
            licences,
            installed: None,
            built_sources: built_sources.then_some(false),
        },
    );
    refuse("check", checked)
}

fn cmd_install(site_path: &Path, verify: bool, only: &[String]) -> Result<i32, Fail> {
    use eb_pipeline::install;
    let s = load_valid(site_path, None, None)?;
    let Some(inst) = &s.install else {
        return Err(Fail::usage("the site file has no [install] table"));
    };
    let tools = install::selected(inst, only).map_err(Fail::usage)?;
    if verify {
        let bad = install::verify(inst, &tools);
        for b in &bad {
            log("ERROR", "install", "-", b);
        }
        return Ok(if bad.is_empty() {
            exit::OK
        } else {
            exit::FAILED
        });
    }
    install::install(inst, &tools, &|m| log("INFO", "install", "-", m))
        .map_err(|e| Fail::new(exit::FAILED, e))?;
    Ok(exit::OK)
}

fn cmd_targets(site_path: &Path, format: TextOrJson) -> Result<i32, Fail> {
    let s = load_valid(site_path, None, None)?;
    let names: Vec<&str> = s.targets.iter().map(|t| t.name.as_str()).collect();
    match format {
        TextOrJson::Text => {
            let mut out = String::new();
            for n in &names {
                out.push_str(n);
                out.push('\n');
            }
            write_stdout_text(&out)?;
        }
        // Compact, unlike write_json: GITHUB_OUTPUT and the like take one `name=value` line.
        TextOrJson::Json => {
            let line = format!("{}\n", serde_json::to_string(&names).expect("serializable"));
            write_stdout_text(&line)?;
        }
    }
    Ok(exit::OK)
}

fn cmd_status(
    site_path: &Path,
    target: Option<&str>,
    last: u16,
    problems_only: bool,
    format: TextOrJson,
) -> Result<i32, Fail> {
    let s = load_valid(site_path, None, None)?;
    if let Some(t) = target {
        s.target(t)?;
    }
    let root = Path::new(&s.filesystems.log_root);
    let runs = if problems_only {
        summary::problem_runs(root, target, last.into())
    } else {
        summary::runs(root, target, last.into())
    }
    .map_err(|e| Fail::new(exit::FAILED, e))?;
    if runs.is_empty() {
        let what = if problems_only {
            "no problematic runs under"
        } else {
            "no runs under"
        };
        log(
            "INFO",
            "status",
            target.unwrap_or("-"),
            &format!("{what} {}", root.display()),
        );
    }
    match format {
        TextOrJson::Text => write_stdout_text(&summary::status_text(&runs))?,
        TextOrJson::Json => write_json(&summary::status_json(root, &runs), None)?,
    }
    Ok(exit::OK)
}

fn cmd_metrics(path: &Path, format: StatusFormat) -> Result<i32, Fail> {
    let (_, value) = exit::read_json_output(path, "eb-pipeline run", exit::USAGE)?;
    let status = metrics::from_result(&value)?;
    match format {
        StatusFormat::Prometheus => write_stdout_text(&metrics::prometheus(&status))?,
        StatusFormat::Json => write_stdout_text(&metrics::status_json(&status))?,
    }
    Ok(exit::OK)
}

fn cmd_audit(
    site_path: &Path,
    target_name: &str,
    findings: Option<&Path>,
    cves: &[String],
    strict: bool,
    out_dir: &Path,
) -> Result<i32, Fail> {
    for cve in cves {
        validate_option_values(&[("--cve", Some(cve))])?;
    }
    let s = load_valid(site_path, None, None)?;
    let target = s.target(target_name)?;
    audit::run(audit::Args {
        site: &s,
        site_file: site_file(site_path),
        target,
        findings,
        cves,
        strict,
        out_dir,
    })
}

fn cmd_init(
    template: Option<&str>,
    list: bool,
    out: Option<&Path>,
    hints: bool,
) -> Result<i32, Fail> {
    if list {
        let mut out = String::new();
        for t in templates::TEMPLATES {
            out.push_str(&format!("{:<16} {}\n", t.name, t.summary));
        }
        write_stdout_text(&out)?;
        return Ok(exit::OK);
    }
    let name = template.unwrap_or_default();
    let t = templates::get(name).ok_or_else(|| {
        Fail::usage(format!(
            "unknown template `{name}`; known: {}",
            templates::TEMPLATES
                .iter()
                .map(|t| t.name)
                .collect::<Vec<_>>()
                .join(", ")
        ))
    })?;
    let wrote_path = match out {
        None => {
            write_stdout_text(t.text)?;
            None
        }
        Some(p) if p == Path::new("-") => {
            write_stdout_text(t.text)?;
            None
        }
        Some(p) => {
            use std::io::Write;
            let mut f = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(p)
                .map_err(|e| {
                    let message = format!("cannot create {}: {e}", p.display());
                    if e.kind() == std::io::ErrorKind::AlreadyExists {
                        Fail::usage(message)
                    } else {
                        Fail::new(exit::FAILED, message)
                    }
                })?;
            let written = f.write_all(t.text.as_bytes()).and_then(|()| f.sync_all());
            drop(f);
            if let Err(e) = written {
                let _ = std::fs::remove_file(p);
                return Err(Fail::new(
                    exit::FAILED,
                    format!("cannot write {}: {e}", p.display()),
                ));
            }
            write_stderr_text(&format!(
                "INFO [init] -: wrote template {} to {}\n",
                t.name,
                p.display()
            ))?;
            Some(p)
        }
    };
    if hints {
        if let Some(p) = wrote_path {
            write_stderr_text(&format!(
                "INFO [init] hint: check the site file with `eb-pipeline check --site {}`\n",
                p.display()
            ))?;
            if t.name == "eessi-site" || t.name == "small-cluster" {
                write_stderr_text(&format!(
                    "INFO [init] hint: list target names with `eb-pipeline targets --site {}`\n",
                    p.display()
                ))?;
                write_stderr_text(
                    "INFO [init] hint: see docs/orgmode/howto/install.org to install from source\n",
                )?;
            }
        } else {
            write_stderr_text(
                "INFO [init] hint: write the template with --out site.toml to print next steps\n",
            )?;
        }
    }
    Ok(exit::OK)
}

fn cmd_closure(command: &ClosureCmd) -> Result<i32, Fail> {
    match command {
        ClosureCmd::Publish {
            site,
            target,
            out,
            prefix,
            cpu_target,
            have,
            format,
            sign_key,
            grant,
            include_sources,
            include_logs,
            json,
            modules,
        } => {
            let s = load_valid(site, None, None)?;
            let report = closure::publish(&closure::PublishArgs {
                site: &s,
                target: target.as_deref(),
                modules,
                out,
                prefix: prefix.as_deref(),
                cpu_target: cpu_target.as_deref(),
                have: have.as_deref(),
                format: format.as_deref(),
                sign_key: sign_key.as_deref(),
                grant: grant.as_deref(),
                include_sources: *include_sources,
                include_logs: *include_logs,
            })?;
            if *json {
                write_json(&to_sorted(&report), None)?;
            } else {
                let mut line = format!(
                    "published {} closure_id={} sha256={}",
                    report.archive, report.closure_id, report.archive_sha256
                );
                if let Some(sig) = &report.sig_path {
                    line.push_str(&format!(" sig={sig}"));
                }
                if let Some(proof) = &report.ledger_proof_path {
                    line.push_str(&format!(" ledger_proof={proof}"));
                }
                line.push('\n');
                write_stdout_text(&line)?;
            }
            Ok(exit::OK)
        }
        ClosureCmd::Verify {
            site,
            sig,
            allowed_signers,
            ledger_proof,
            ledger_pubkey,
            json,
            archive,
        } => {
            let s = load_valid(site, None, None)?;
            let out = closure::verify(&closure::VerifyArgs {
                site: &s,
                archive,
                sig: sig.as_deref(),
                allowed_signers: allowed_signers.as_deref(),
                ledger_proof: ledger_proof.as_deref(),
                ledger_pubkey: ledger_pubkey.as_deref(),
                json: *json,
            })?;
            write_stdout_text(&out)?;
            Ok(exit::OK)
        }
    }
}

fn cmd_completions(shell: CompletionShell, out_dir: &Path) -> Result<i32, Fail> {
    let mut cmd = Cli::command();
    std::fs::create_dir_all(out_dir).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot create {}: {e}", out_dir.display()),
        )
    })?;
    match shell {
        CompletionShell::Bash => generate_to(shells::Bash, &mut cmd, "eb-pipeline", out_dir)
            .map_err(|e| {
                Fail::new(
                    exit::FAILED,
                    format!("cannot write completions in {}: {e}", out_dir.display()),
                )
            })?,
        CompletionShell::Zsh => generate_to(shells::Zsh, &mut cmd, "eb-pipeline", out_dir)
            .map_err(|e| {
                Fail::new(
                    exit::FAILED,
                    format!("cannot write completions in {}: {e}", out_dir.display()),
                )
            })?,
        CompletionShell::Fish => generate_to(shells::Fish, &mut cmd, "eb-pipeline", out_dir)
            .map_err(|e| {
                Fail::new(
                    exit::FAILED,
                    format!("cannot write completions in {}: {e}", out_dir.display()),
                )
            })?,
    };
    Ok(exit::OK)
}

fn cmd_man(out_dir: &Path) -> Result<i32, Fail> {
    std::fs::create_dir_all(out_dir).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot create {}: {e}", out_dir.display()),
        )
    })?;
    let cmd = Cli::command();
    let man = clap_mangen::Man::new(cmd.clone());
    let mut out = Vec::new();
    man.render(&mut out).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot render man page for {}: {e}", cmd.get_name()),
        )
    })?;
    let path = out_dir.join("eb-pipeline.1");
    util::write_atomic(&path, &out).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot write {}: {e}", path.display()),
        )
    })?;
    Ok(exit::OK)
}

fn timestamp_id() -> String {
    chrono::Utc::now().format("%Y%m%d_%H%M%S").to_string()
}

struct Mode<'a> {
    out: Option<&'a Path>,
    result: Option<&'a Path>,
    plan_out: Option<&'a Path>,
    metrics_file: Option<&'a Path>,
    shard_plan: Option<&'a Path>,
    dry: bool,
    is_run: bool,
    oom_node: Option<&'a str>,
    resume_result: Option<&'a Path>,
}

fn validate_option_values(values: &[(&str, Option<&str>)]) -> Result<(), Fail> {
    for &(option, value) in values {
        let Some(value) = value else {
            continue;
        };
        if value.trim().is_empty() || value.chars().any(char::is_control) {
            return Err(Fail::usage(format!(
                "{option} must be non-empty and contain no control characters"
            )));
        }
    }
    Ok(())
}

/// Which file `path` names, when it names one: device, inode and
/// modification time. The result is written to a new file renamed into
/// place, so a different identity after a run is a result that run wrote.
fn file_identity(path: &Path) -> Option<(u64, u64, i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::metadata(path)
        .ok()
        .map(|m| (m.dev(), m.ino(), m.mtime(), m.mtime_nsec()))
}

/// Append one `EASYCONFIG STATUS[: note]` row per line of the result at
/// `result` to `summary`; a WARN when either cannot be read or written.
fn append_summary(result: &Path, summary: &Path) {
    use std::io::Write;
    let Ok(text) = std::fs::read_to_string(result) else {
        return;
    };
    let rows = match serde_json::from_str::<serde_json::Value>(&text) {
        Ok(v) => v["lines"]
            .as_array()
            .map(|lines| {
                lines
                    .iter()
                    .map(|l| {
                        let word = l["status"].as_str().unwrap_or("unknown").to_uppercase();
                        let note = l["note"]
                            .as_str()
                            .map(|n| format!(": {n}"))
                            .unwrap_or_default();
                        format!(
                            "{:<60} {word}{note}\n",
                            l["easyconfig"].as_str().unwrap_or("?")
                        )
                    })
                    .collect::<String>()
            })
            .unwrap_or_default(),
        Err(e) => {
            log(
                "WARN",
                "run",
                "-",
                &format!("cannot read {}: {e}", result.display()),
            );
            return;
        }
    };
    let written = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(summary)
        .and_then(|mut f| f.write_all(rows.as_bytes()));
    if let Err(e) = written {
        log(
            "WARN",
            "run",
            "-",
            &format!("cannot write {}: {e}", summary.display()),
        );
    }
}

/// Refuse the lines `[build_types.NAME]` keeps out of a build of that type:
/// one that carries a refused option, or names a refused easyconfig.
fn refuse_strays(s: &schema::Site, build_type: &str, lines: &[util::ListLine]) -> Result<(), Fail> {
    let Some(bt) = s.build_types.get(build_type) else {
        return Ok(());
    };
    let fnmatch = eb_pipeline::exec::fnmatch;
    let mut bad = 0;
    for l in lines {
        let file = l.easyconfig.rsplit('/').next().unwrap_or(&l.easyconfig);
        let option = l.args.iter().find_map(|a| {
            let name = a.split('=').next().unwrap_or(a);
            (name.starts_with("--") && bt.refuse_options.iter().any(|p| fnmatch(p, name)))
                .then_some(name)
        });
        let why = match option {
            Some(o) => format!("carries {o}"),
            None if bt.refuse_easyconfigs.iter().any(|p| fnmatch(p, file)) => {
                format!("builds {file}")
            }
            None => continue,
        };
        log(
            "ERROR",
            "run",
            "-",
            &format!(
                "a {build_type} build refuses this line, which {why}: {}",
                l.raw
            ),
        );
        bad += 1;
    }
    if bad == 0 {
        return Ok(());
    }
    Err(Fail::new(
        exit::REFUSED,
        format!("{bad} line(s) of the list are not built in a {build_type} build: build_types.{build_type} refuses them"),
    ))
}

/// `lines` with `-f` added to each that starts with a name of `force`,
/// and whether any did; a name that is not an easyconfig file name is
/// refused with 78.
fn force_lines(
    mut lines: Vec<util::ListLine>,
    force: &[String],
) -> Result<(Vec<util::ListLine>, bool), Fail> {
    for f in force {
        let ok = f.len() > 3
            && f.ends_with(".eb")
            && f.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b));
        if !ok {
            return Err(Fail::new(
                exit::REFUSED,
                format!(
                    "--force `{}` is not an easyconfig file name",
                    f.chars().take(80).collect::<String>()
                ),
            ));
        }
    }
    let mut any = false;
    for l in &mut lines {
        if force.iter().any(|f| l.raw.starts_with(f.as_str())) {
            l.args.push("-f".into());
            l.raw.push_str(" -f");
            log("INFO", "run", "-", &format!("forced: {}", l.raw));
            any = true;
        }
    }
    Ok((lines, any))
}

fn cmd_plan_or_run(c: &Common, m: Mode) -> Result<i32, Fail> {
    let Mode {
        out,
        result,
        plan_out,
        metrics_file,
        shard_plan,
        dry,
        is_run,
        oom_node,
        resume_result,
    } = m;
    validate_option_values(&[
        ("--build-type", Some(c.build_type.as_str())),
        ("--run-id", c.run_id.as_deref()),
        ("--node", oom_node),
    ])?;
    let source_inputs = [
        ("--site", Some(c.site.as_path())),
        ("--list", c.list.as_deref()),
    ];
    let refuse_alias = |output_option, output, inputs: &[(&str, Option<&Path>)]| {
        util::refuse_output_alias(output_option, output, inputs).map_err(Fail::usage)
    };
    refuse_alias("--out", out, &source_inputs)?;
    refuse_alias("--result", result, &source_inputs)?;
    if let Some(plan_out) = plan_out {
        if plan_out == Path::new("-") {
            return Err(Fail::usage("--plan-out must name a file"));
        }
        refuse_alias(
            "--plan-out",
            Some(plan_out),
            &[
                ("--site", Some(c.site.as_path())),
                ("--list", c.list.as_deref()),
                ("--result", result),
                ("--metrics-file", metrics_file),
                ("--resume-result", resume_result),
            ],
        )?;
    }
    if let Some(metrics_file) = metrics_file {
        refuse_alias(
            "--metrics-file",
            Some(metrics_file),
            &[
                ("--site", Some(c.site.as_path())),
                ("--list", c.list.as_deref()),
                ("--result", result),
                ("--resume-result", resume_result),
            ],
        )?;
    }
    if let Some(stamp) = c.log_stamp.as_deref().filter(|s| !util::is_log_stamp(s)) {
        return Err(Fail::usage(format!(
            "--log-stamp `{stamp}` is not a UTC time as YYYYMMDD_HHMMSS"
        )));
    }
    let (mut s, errs) = {
        let s = site::load_for(&c.site, Some(&c.build_type))?;
        let e = site::validate(&s, None);
        (s, e)
    };
    if !errs.is_empty() {
        for e in &errs {
            log("ERROR", "check", &s.site.name, e);
        }
        // A licence gate failure refuses the run; every other problem is invalid input.
        let licence_only = errs.iter().all(|e| e.starts_with("licences"));
        let code = if is_run && licence_only {
            exit::REFUSED
        } else {
            exit::USAGE
        };
        return Err(Fail::new(
            code,
            format!("{} problem(s) in the site file", errs.len()),
        ));
    }
    // Before anything starts: a variable that loads code the site did not
    // choose refuses the run, and one the site drops goes, with a WARN.
    if is_run {
        if let Some(env) = &s.environment {
            if let Some(n) = env
                .refuse
                .iter()
                .find(|n| std::env::var_os(n).is_some_and(|v| !v.is_empty()))
            {
                return Err(Fail::new(
                    exit::REFUSED,
                    format!("{n} is set, which environment.refuse names: a run does not start with code loaded through the environment"),
                ));
            }
            for n in &env.drop {
                if let Some(v) = std::env::var_os(n) {
                    log(
                        "WARN",
                        "run",
                        &s.site.name,
                        &format!("dropping the inherited {n} ({})", v.to_string_lossy()),
                    );
                    std::env::remove_var(n);
                }
            }
            if !env.keep.is_empty() || !env.set.is_empty() {
                name_the_environment(&s.site.name, &env.keep, &env.set);
            }
        }
    }
    physical_log_root(&mut s);
    let target = s.target(&c.target)?;
    let sources = s.sources_on();
    if c.offline_bundle.is_some() {
        if is_run && c.offline_bundle.as_ref().is_some_and(|path| path.exists()) {
            return Err(Fail::usage(
                "--offline-bundle must name an absent path for run",
            ));
        }
        let Some(conf) = sources else {
            return Err(Fail::usage(
                "--offline-bundle needs an enabled [sources] table with prefetch = true",
            ));
        };
        let easyconfigs = if conf.easyconfigs.is_empty() {
            s.shards
                .as_ref()
                .map(|shards| shards.easyconfigs.as_slice())
                .unwrap_or_default()
        } else {
            conf.easyconfigs.as_slice()
        };
        if easyconfigs.is_empty() {
            return Err(Fail::usage(
                "--offline-bundle needs sources.easyconfigs or shards.easyconfigs",
            ));
        }
        if s.filesystems.source_paths.is_empty() {
            return Err(Fail::usage(
                "--offline-bundle needs filesystems.source_paths",
            ));
        }
        if c.require_offline && conf.offline_wrapper.is_empty() {
            return Err(Fail::usage(
                "--require-offline needs sources.offline_wrapper",
            ));
        }
    }
    let package_input = c
        .package_plan
        .as_deref()
        .map(package_plan::load)
        .transpose()?;
    let (input_name, lines) = if let Some(input) = &package_input {
        let name = input.bundle.to_str().ok_or_else(|| {
            Fail::usage("--package-plan path is not valid UTF-8 and cannot be represented in JSON")
        })?;
        (name.to_string(), input.lines.clone())
    } else {
        let list = c.list.as_deref().expect("clap requires one input");
        let lines = if easystack::is_easystack(list) {
            easystack::read(list).map_err(Fail::usage)?
        } else {
            let list_text = util::read_text_file(list)
                .map_err(|e| Fail::usage(format!("cannot read list {}: {e}", list.display())))?;
            util::parse_list(&list_text)?
        };
        let name = list.to_str().ok_or_else(|| {
            Fail::usage("--list path is not valid UTF-8 and cannot be represented in JSON")
        })?;
        (name.to_string(), lines)
    };
    if let Some(policy) = &s.list {
        for l in &lines {
            if let Some(why) = eb_pipeline::plan::written_refusal(policy, l) {
                return Err(Fail::new(exit::REFUSED, why));
            }
        }
    }
    let (lines, forced) = force_lines(lines, &c.force)?;
    refuse_strays(&s, &c.build_type, &lines)?;
    // Only a run fetches: plan shows a pinned line as it stands.
    let (lines, pinned) = match (&s.easyblocks_pins, is_run) {
        (Some(conf), true) => eb_pipeline::easyblocks_pins::apply(conf, lines)
            .map_err(|e| Fail::new(exit::REFUSED, format!("easyblocks pins: {e}")))?,
        _ => (lines, false),
    };
    if lines.is_empty() {
        return Err(Fail::usage(format!("input {input_name} holds no lines")));
    }
    let log_stamp = c.log_stamp.clone().unwrap_or_else(|| {
        if is_run {
            timestamp_id()
        } else {
            "<log-stamp>".into()
        }
    });
    let run_id = c.run_id.clone().unwrap_or_else(|| {
        if is_run {
            log_stamp.clone()
        } else {
            "<run-id>".into()
        }
    });
    let scope = Scope {
        site: &s,
        site_file: site_file(&c.site),
        target,
        build_type: Some(&c.build_type),
        run_id,
        log_stamp,
    };
    let mut planner = Planner::new(scope, input_name);
    planner.forced = forced;
    planner.pinned = pinned;
    planner.offline_bundle = c.offline_bundle.clone();
    if c.require_offline {
        planner.offline_wrapper = sources
            .expect("offline bundle checked sources")
            .offline_wrapper
            .clone();
    }
    planner.package_plan = package_input;
    planner.verify_package_plan = c.verify_package_plan;
    if !is_run {
        let units = match shard_plan {
            Some(d) => Some(read_units(d)?),
            None => None,
        };
        let mut plan = build_plan(&planner, &lines, units.as_deref())?;
        if let Some(conf) = s.attest_on() {
            let Some(list_path) = c.list.as_deref() else {
                return Err(Fail::usage("attest needs --list"));
            };
            plan.input_attestation = Some(eb_pipeline::attest::append(
                &eb_pipeline::attest::Request {
                    site: &s,
                    attest: conf,
                    site_path: &c.site,
                    list_path,
                    lines: &lines,
                    target: &c.target,
                },
            )?);
        }
        write_json(&to_sorted(&plan), out)?;
        return Ok(exit::OK);
    }
    if !dry {
        tools::check_versions(&s, false)?;
        if c.offline_bundle.is_some() {
            tools::check_one(&s, tools::Tool::EbStack, true).map_err(Fail::usage)?;
        }
    }
    install_handlers();
    // The admission anchor lives as long as this function: dropping it,
    // however the run ends, cancels the job.
    let _anchor = match s.admission_on().filter(|a| !a.anchor.is_empty()) {
        Some(a) if !dry => {
            let name = format!("{}-{}-admission", planner.scope.run_id, c.target);
            let sch = &s.scheduler;
            let slurm = eb_pipeline::anchor::Slurm {
                sbatch: sch.sbatch.clone().unwrap_or_default(),
                squeue: sch.squeue.clone().unwrap_or_default(),
                scancel: sch.scancel.clone().unwrap_or_default(),
            };
            let held = eb_pipeline::anchor::hold(
                &slurm,
                &util::self_exe(),
                &a.anchor,
                &name,
                a.anchor_wait_seconds,
                15,
                &eb_pipeline::run::signal_exit,
            )?;
            std::env::set_var(&a.job_id_env, held.id());
            log(
                "INFO",
                "admission",
                &c.target,
                &format!(
                    "anchor job {} holds the inode reservations of this run",
                    held.id()
                ),
            );
            Some(held)
        }
        _ => None,
    };
    let before = (!dry && s.watch_on().is_some()).then(|| watch::listings(&planner, &lines));
    let saved_units = match shard_plan {
        Some(d) => Some(read_units(d)?),
        None => None,
    };
    let (prior, resume_refused) = match resume_result {
        Some(path) if !dry => {
            if s.resume_on().is_none() {
                return Err(Fail::usage("--resume-result needs [resume] enabled = true"));
            }
            match eb_pipeline::resume::load(path) {
                Ok(p) => (Some(p), None),
                Err(f) if f.code == exit::REFUSED => (None, Some(f.msg)),
                Err(f) => return Err(f),
            }
        }
        _ => (None, None),
    };
    let started_at = chrono::Utc::now();
    let began = Instant::now();
    let mut res = run(
        &planner,
        &lines,
        &Options {
            dry_run: dry,
            shard_units: saved_units.as_deref(),
            oom_node,
            resume: prior.as_ref(),
            resume_refused: resume_refused.as_deref(),
            plan_out,
        },
    );
    if let Some(m) = &res.message {
        log("ERROR", "run", &c.target, m);
    }
    if !dry && res.exit_code == 0 {
        if let Some(conf) = s.sbom_on() {
            match sbom::store(&s, conf, &summary::run_dir(&res)) {
                Ok(path) => log(
                    "INFO",
                    "sbom",
                    &c.target,
                    &format!("wrote {}", path.display()),
                ),
                Err(f) => {
                    log("ERROR", "sbom", &c.target, &f.msg);
                    res.message = Some(f.msg);
                    res.exit_code = f.code;
                }
            }
        }
    }
    if !dry {
        res.started_at = started_at.to_rfc3339();
        res.ended_at = chrono::Utc::now().to_rfc3339();
        res.duration_seconds = eb_pipeline::run::seconds(began.elapsed());
        if let Some(before) = &before {
            watch::record_run(&planner, &lines, &res, before);
        }
        let mut output_errors = Vec::new();
        if let Err(f) = write_summary_with_pending_signal(
            &s,
            &mut res,
            "run",
            result,
            None,
            &planner.offline_wrapper,
        ) {
            output_errors.push(f.msg);
        }
        let value = to_sorted(&res);
        if let Some(p) = result {
            if let Err(f) = write_json(&value, Some(p)) {
                output_errors.push(f.msg);
            }
        }
        if let Some(p) = metrics_file {
            match metrics::from_result(&value) {
                Ok(status) => {
                    if let Err(e) = metrics::write_atomic(p, &metrics::prometheus(&status)) {
                        output_errors.push(format!("cannot write metrics {}: {e}", p.display()));
                    }
                }
                Err(f) => output_errors.push(f.msg),
            }
        }
        if !output_errors.is_empty() {
            return Err(signal_outranks(
                res.exit_code,
                Fail::new(exit::FAILED, output_errors.join("; ")),
            ));
        }
    }
    Ok(res.exit_code)
}

/// A signal ends a run with 130 or 143 whatever else went wrong, an output
/// file that could not be written included; the message is still printed.
fn signal_outranks(run_code: i32, failure: Fail) -> Fail {
    match run_code {
        exit::SIGINT | exit::SIGTERM => Fail::new(run_code, failure.msg),
        _ => failure,
    }
}

fn write_summary_with_pending_signal(
    s: &schema::Site,
    res: &mut RunResult,
    command: &str,
    result: Option<&Path>,
    watch: Option<serde_json::Value>,
    offline_wrapper: &[String],
) -> Result<(), Fail> {
    apply_pending_signal(&mut res.exit_code, &mut res.interrupted_by);
    let written = write_summary(s, res, command, result, watch, offline_wrapper);
    apply_pending_signal(&mut res.exit_code, &mut res.interrupted_by);
    written
}

/// Merge a target's run into its run directory's summary. A problem writing
/// the summary fails the command.
fn write_summary(
    s: &schema::Site,
    res: &RunResult,
    command: &str,
    result: Option<&Path>,
    watch: Option<serde_json::Value>,
    offline_wrapper: &[String],
) -> Result<(), Fail> {
    let dir = summary::run_dir(res);
    let entry = summary::entry(res, command, result, watch);
    match summary::record(&s.site.name, entry, &dir) {
        Ok(_) => {
            log(
                "INFO",
                "summary",
                &res.target,
                &format!(
                    "{} and {} written in {}",
                    summary::JSON,
                    summary::HTML,
                    dir.display()
                ),
            );
            notify::send(
                s,
                &res.target,
                res.exit_code,
                &dir.join(summary::JSON),
                offline_wrapper,
            );
            Ok(())
        }
        Err(e) => Err(Fail::new(
            exit::FAILED,
            format!("cannot write run summary: {e}"),
        )),
    }
}

struct WatchArgs<'a> {
    site: &'a Path,
    target: &'a str,
    build_type: &'a str,
    run_id: Option<&'a str>,
    log_stamp: Option<&'a str>,
    dry_run: bool,
    adopt: bool,
    plan_out: Option<&'a Path>,
    result: Option<&'a Path>,
}

/// Watch scratch removed on drop unless retention was requested.
///
/// A dry run that points at eb-stack's files, an interrupted rebuild, and an
/// error that names a file in the directory keep it. Every other return,
/// including a failed stdout write, removes it.
struct ScratchDir {
    path: PathBuf,
    cited: String,
    retain: bool,
}

impl ScratchDir {
    fn new(path: &Path) -> Self {
        Self {
            path: path.to_path_buf(),
            cited: path.display().to_string(),
            retain: false,
        }
    }

    fn retain(&mut self) {
        self.retain = true;
    }

    /// Keep the directory when `result` names a file inside it.
    fn keep_cited<T>(&mut self, result: Result<T, Fail>) -> Result<T, Fail> {
        if let Err(err) = &result {
            if err.msg.contains(&self.cited) {
                self.retain();
            }
        }
        result
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        if !self.retain {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }
}

fn cmd_watch(w: &WatchArgs) -> Result<i32, Fail> {
    validate_option_values(&[("--build-type", Some(w.build_type)), ("--run-id", w.run_id)])?;
    if let Some(stamp) = w.log_stamp.filter(|s| !util::is_log_stamp(s)) {
        return Err(Fail::usage(format!(
            "--log-stamp `{stamp}` is not a UTC time as YYYYMMDD_HHMMSS"
        )));
    }
    util::refuse_output_alias(
        "--plan-out",
        w.plan_out,
        &[("--site", Some(w.site)), ("--result", w.result)],
    )
    .map_err(Fail::usage)?;
    util::refuse_output_alias("--result", w.result, &[("--site", Some(w.site))])
        .map_err(Fail::usage)?;
    let s = load_valid(w.site, None, Some(w.build_type))?;
    let target = s.target(w.target)?;
    let Some(conf) = s.watch_on() else {
        return Err(Fail::new(
            exit::REFUSED,
            "the site has no [watch] table, or it is disabled, so no install is recorded to watch",
        ));
    };
    let log_stamp = w.log_stamp.map_or_else(timestamp_id, str::to_string);
    // The selector chose the lines that built the recorded installs, and the
    // rebuild list holds lines without its option, such as a vanished EESSI
    // module's, which it would leave out.
    let target = &schema::Target {
        select: None,
        ..target.clone()
    };
    let scope = Scope {
        site: &s,
        site_file: site_file(w.site),
        target,
        build_type: Some(w.build_type),
        run_id: w.run_id.map_or_else(|| log_stamp.clone(), str::to_string),
        log_stamp,
    };
    let list = format!("{}/watch.list", scope.log_dir());
    let planner = Planner::new(scope, list.clone());
    let name = target.name.as_str();
    let say = |m: &str| log("INFO", "watch", name, m);
    let state_dir = planner.scope.watch_state_dir().expect("[watch] is on");
    install_handlers();
    let _lock = watch::hold(&state_dir, name)?;
    let work = watch::work_dir(&planner, "plan")?;
    // Drop removes this directory unless a path below keeps it.
    let mut scratch = ScratchDir::new(&work);
    let (probe, env) = scratch.keep_cited(watch::probe(&planner, &work))?;
    let revision = watch::revision_of(&probe)?;
    watch::check_dirs(&probe)?;
    // A newer versions/YYYY.MM directory, while this module environment
    // still loads the older generation, is only detected. Choosing what to
    // rebuild for the new generation is eb-stack's, and watch does not ask.
    if !w.adopt {
        if let Some(repo) = &probe.repository {
            let versions = eessi::versions_dir(repo);
            match eessi::newer_generation(&versions, &probe.version) {
                Ok(Some(newer)) => {
                    return Err(Fail::new(
                        exit::TEMPFAIL,
                        format!(
                            "EESSI {newer} is a directory under {}, and the module environment of target {name} loads {}; watch detects that and does not ask eb-stack for a rebuild set",
                            versions.display(),
                            probe.version
                        ),
                    ));
                }
                Ok(None) => {}
                Err(e) => {
                    return Err(Fail::new(
                        exit::TEMPFAIL,
                        format!("cannot list {}: {e}", versions.display()),
                    ));
                }
            }
        }
    }
    let at = revision
        .map(|r| format!(" at revision {r}"))
        .unwrap_or_default();
    let eessi_now = format!("EESSI {} {}{at}", probe.version, probe.software_subdir);
    let local_dir = watch::local_modules_dir(&planner);
    if w.adopt {
        let found = eessi::scan(std::slice::from_ref(&local_dir));
        let installs: Vec<watch::ToRecord> = found
            .values()
            .filter_map(|m| {
                let ec = m.easyconfig.as_deref()?;
                Some(watch::ToRecord {
                    module: m.name.clone(),
                    easyconfig: ec.rsplit('/').next().unwrap_or(ec).to_string(),
                    args: Vec::new(),
                    how: "adopted",
                })
            })
            .collect();
        if found.len() > installs.len() {
            say(&format!(
                "{} module(s) in {local_dir} have no easyconfig in their install and are not adopted",
                found.len() - installs.len()
            ));
        }
        if w.dry_run {
            let mut out = String::new();
            for i in &installs {
                out.push_str(&i.module);
                out.push('\n');
            }
            write_stdout_text(&out)?;
            say(&format!(
                "dry run: would adopt {} against {eessi_now}",
                installs.len()
            ));
            return Ok(exit::OK);
        }
        watch::need_eb_stack(&s)?;
        let names = scratch.keep_cited(watch::record(
            &planner, &work, &probe, revision, &installs, true,
        ))?;
        say(&format!(
            "adopted {} against {eessi_now}: {}",
            names.len(),
            names.join(", ")
        ));
        return Ok(exit::OK);
    }
    let state = watch::load(&state_dir, name).map_err(|e| Fail::new(exit::FAILED, e))?;
    if state.installs.is_empty() {
        log(
            "WARN",
            "watch",
            name,
            &format!(
                "no install is recorded in {}: a run with [watch] records what it builds, and watch --adopt what is installed",
                watch::state_path(&state_dir, name).display()
            ),
        );
        return Ok(exit::OK);
    }
    let other = watch::other_eessi(&state, &probe);
    if let Some((_, first)) = other.first() {
        if w.dry_run {
            let width = other.iter().map(|(m, _)| m.len()).max().unwrap_or(0);
            let mut out = String::new();
            for (m, i) in &other {
                out.push_str(&format!(
                    "{m:<width$}  built against EESSI {} {}\n",
                    i.eessi_version, i.software_subdir
                ));
            }
            write_stdout_text(&out)?;
        }
        return Err(Fail::new(
            exit::REFUSED,
            format!(
                "the module environment of target {name} loads EESSI {} {}, and {} of {} recorded installs were built against EESSI {} {}; a rebuild in place would mix the two: build the stack for the new EESSI (eb-stack stack gap lists what it lacks), then record it with watch --adopt",
                probe.version,
                probe.software_subdir,
                other.len(),
                state.installs.len(),
                first.eessi_version,
                first.software_subdir
            ),
        ));
    }
    let print = |doc: &watch::PlanDoc| -> Result<(), Fail> {
        if w.dry_run {
            write_stdout_text(&doc.text())?;
        } else {
            doc.text().lines().for_each(say);
        }
        Ok(())
    };
    let abi_conf = conf.abi_drift.as_ref().filter(|a| a.enabled);
    let (abi_now, abi_fields) = if let Some(a) = abi_conf {
        let now = scratch.keep_cited(watch::abi_baseline(&planner, &work, a))?;
        let changed = watch::abi_changes(a, &state, &now);
        (Some(now), changed)
    } else {
        (None, Vec::new())
    };
    let abi_needs_update = abi_now
        .as_ref()
        .is_some_and(|a| state.abi_baseline.as_ref() != Some(a));
    let write_plan = |doc: &watch::PlanDoc| match w.plan_out {
        Some(path) => write_json(&to_sorted(doc), Some(path)),
        None => Ok(()),
    };
    if watch::unchanged_at(&state, &probe, revision) && abi_fields.is_empty() && !abi_needs_update {
        let doc = watch::PlanDoc::unchanged(name, &probe, revision, &state);
        write_plan(&doc)?;
        print(&doc)?;
        return Ok(exit::OK);
    }
    let mut verdicts = watch::assess(&state, &probe.modules_dirs, &local_dir, conf.rebuild_review);
    let mut staged: Option<watch::Universe> = None;
    if !abi_fields.is_empty() {
        watch::need_eb_stack(&s)?;
        say(&format!(
            "host ABI changed in {} field(s): {}",
            abi_fields.len(),
            abi_fields
                .iter()
                .map(|f| f.field.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        ));
        let u = scratch.keep_cited(watch::stage(
            &work,
            &eessi::scan(&probe.modules_dirs),
            &eessi::scan(std::slice::from_ref(&local_dir)),
        ))?;
        scratch.keep_cited(watch::apply_abi_changes(
            &planner,
            &work,
            &u,
            &mut verdicts,
            &abi_fields,
            conf.rebuild_review,
            &probe.software_subdir,
        ))?;
        staged = Some(u);
    }
    let mut doc;
    if verdicts.iter().any(|v| v.action == "rebuild") {
        if let Err(f) = watch::need_eb_stack(&s) {
            let doc = watch::PlanDoc::new(name, &probe, revision, verdicts);
            write_plan(&doc)?;
            print(&doc)?;
            return Err(Fail::new(
                f.code,
                format!(
                    "{}; without it neither the order of the rebuild nor the installs that depend on it are known, and nothing is rebuilt",
                    f.msg
                ),
            ));
        }
        let u = match staged.take() {
            Some(u) => u,
            None => scratch.keep_cited(watch::stage(
                &work,
                &eessi::scan(&probe.modules_dirs),
                &eessi::scan(std::slice::from_ref(&local_dir)),
            ))?,
        };
        scratch.keep_cited(watch::cascade(
            &planner,
            &work,
            &u,
            &mut verdicts,
            conf.rebuild_review,
            &probe.software_subdir,
        ))?;
        let vanished = verdicts
            .iter()
            .any(|v| v.action == "rebuild" && v.changes.iter().any(|c| c.change == "vanished"));
        let robot = if vanished {
            watch::robot_trees(conf, &env)
        } else {
            Vec::new()
        };
        if vanished && robot.is_empty() {
            let doc = watch::PlanDoc::new(name, &probe, revision, verdicts);
            write_plan(&doc)?;
            print(&doc)?;
            return Err(Fail::new(
                exit::REFUSED,
                "a dependency vanished from EESSI, and eb-stack has no easyconfig tree to plan its local build from: set [watch] easyconfigs, or load EasyBuild in [modules] init",
            ));
        }
        let ordered = scratch.keep_cited(watch::order(&planner, &work, &u, &verdicts, &robot))?;
        doc = watch::PlanDoc::new(name, &probe, revision, verdicts);
        doc.rebuild = ordered;
    } else {
        doc = watch::PlanDoc::new(name, &probe, revision, verdicts);
    }
    write_plan(&doc)?;
    if !conf.rebuild_review {
        for v in doc.installs.iter().filter(|v| v.action == "keep") {
            if let Some(c) = v.changes.iter().find(|c| c.class == "review") {
                log(
                    "WARN",
                    "watch",
                    name,
                    &format!(
                        "{} kept although {} {} ({}), as rebuild_review = false",
                        v.module, c.module, c.change, c.class
                    ),
                );
            }
        }
    }
    print(&doc)?;
    if w.dry_run {
        if !doc.rebuild.is_empty() {
            say(&format!(
                "dry run: nothing rebuilt; eb-stack's files are in {}",
                work.display()
            ));
            scratch.retain();
        }
        return Ok(exit::OK);
    }
    if doc.rebuild.is_empty() {
        if let Err(f) = watch::settle(
            &planner,
            &probe,
            revision,
            &doc.installs,
            None,
            abi_now.as_ref(),
        ) {
            log(
                "WARN",
                "watch",
                name,
                &format!("record not updated: {}", f.msg),
            );
        }
        return Ok(exit::OK);
    }
    let log_dir = PathBuf::from(planner.scope.log_dir());
    std::fs::create_dir_all(&log_dir).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot create {}: {e}", log_dir.display()),
        )
    })?;
    let rebuild_list = doc.rebuild.join("\n") + "\n";
    util::write_atomic(Path::new(&list), rebuild_list.as_bytes())
        .map_err(|e| Fail::new(exit::FAILED, format!("cannot write {list}: {e}")))?;
    write_json(&to_sorted(&doc), Some(&log_dir.join("watch-plan.json")))?;
    let lines = util::parse_list(&(doc.rebuild.join("\n") + "\n"))?;
    tools::check_versions(&s, false)?;
    let before = watch::listings(&planner, &lines);
    let mut res = run(
        &planner,
        &lines,
        &Options {
            dry_run: false,
            shard_units: None,
            oom_node: None,
            resume: None,
            resume_refused: None,
            plan_out: None,
        },
    );
    if let Some(m) = &res.message {
        log("ERROR", "run", name, m);
    }
    if res.interrupted_by.is_some() {
        scratch.retain();
    } else {
        let rebuild = Some((lines.as_slice(), &res, &before));
        match watch::settle(
            &planner,
            &probe,
            revision,
            &doc.installs,
            rebuild,
            abi_now.as_ref(),
        ) {
            Ok(names) if !names.is_empty() => say(&format!(
                "recorded {} against {eessi_now}: {}",
                names.len(),
                names.join(", ")
            )),
            Ok(_) => {}
            Err(f) => log(
                "WARN",
                "watch",
                name,
                &format!(
                    "record not updated: {}; the next watch plans from the record as it was",
                    f.msg
                ),
            ),
        }
    }
    let mut output_errors = Vec::new();
    if let Err(f) = write_summary_with_pending_signal(
        &s,
        &mut res,
        "watch",
        w.result,
        Some(to_sorted(&doc)),
        &[],
    ) {
        output_errors.push(f.msg);
    }
    if let Some(p) = w.result {
        if let Err(f) = write_json(&to_sorted(&res), Some(p)) {
            output_errors.push(f.msg);
        }
    }
    if !output_errors.is_empty() {
        return Err(signal_outranks(
            res.exit_code,
            Fail::new(exit::FAILED, output_errors.join("; ")),
        ));
    }
    Ok(res.exit_code)
}

fn cmd_verify(
    site_path: &Path,
    list_path: Option<&Path>,
    recorded_list: bool,
    target: &str,
    build_type: &str,
    from: &Path,
) -> Result<i32, Fail> {
    let (s, errs) = {
        let s = site::load_for(site_path, Some(build_type))?;
        let e = site::validate(&s, None);
        (s, e)
    };
    if !errs.is_empty() {
        for e in &errs {
            log("ERROR", "check", &s.site.name, e);
        }
        return Err(Fail::usage(format!(
            "{} problem(s) in the site file",
            errs.len()
        )));
    }
    let Some(conf) = s.attest_on() else {
        return Err(Fail::usage("verify needs [attest] enabled = true"));
    };
    let (_, doc) = exit::read_json_output(from, "eb-pipeline plan or run", exit::USAGE)?;
    let stored = match doc.get("input_attestation") {
        Some(v) => serde_json::from_value(v.clone()).map_err(|e| {
            Fail::usage(format!(
                "{} input_attestation is not a record and a proof: {e}",
                from.display()
            ))
        })?,
        None => {
            return Err(Fail::new(
                exit::REFUSED,
                format!("{} has no input_attestation", from.display()),
            ))
        }
    };
    let list = if recorded_list {
        doc.get("list")
            .and_then(serde_json::Value::as_str)
            .map(Path::new)
            .ok_or_else(|| {
                Fail::usage(format!(
                    "{} has no string `list` for --recorded-list",
                    from.display()
                ))
            })?
    } else {
        list_path.expect("clap requires --list or --recorded-list")
    };
    let lines = if easystack::is_easystack(list) {
        easystack::read(list).map_err(Fail::usage)?
    } else {
        let list_text = util::read_text_file(list)
            .map_err(|e| Fail::usage(format!("cannot read list {}: {e}", list.display())))?;
        util::parse_list(&list_text)?
    };
    if lines.is_empty() {
        return Err(Fail::usage(format!(
            "list {} holds no lines",
            list.display()
        )));
    }
    if s.target(target).is_err() {
        return Err(Fail::usage(format!("no target {target}")));
    }
    eb_pipeline::attest::verify(
        &eb_pipeline::attest::Request {
            site: &s,
            attest: conf,
            site_path,
            list_path: list,
            lines: &lines,
            target,
        },
        &stored,
    )?;
    write_stdout_text(&format!("verified input record {}\n", stored.record_sha256))?;
    Ok(exit::OK)
}

/// Whether the value of `arg` of subcommand `sub` was typed on the command
/// line. Clap also counts a value read from an environment variable as
/// present, so a declared requirement or conflict cannot tell the two apart.
fn typed_on_command_line(matches: &ArgMatches, sub: &str, arg: &str) -> bool {
    matches
        .subcommand_matches(sub)
        .and_then(|matches| matches.value_source(arg))
        == Some(ValueSource::CommandLine)
}

/// `check --target` selects what the stack checks read, so on the command
/// line it needs `--stack-checks`. The variable `EB_PIPELINE_TARGET` is set
/// for every command of a run, `check` included, and is not an error there.
fn refuse_target_without_checks(cli: &Cli, matches: &ArgMatches) {
    let Cmd::Check {
        target: Some(_),
        stack_checks,
        ..
    } = &cli.command
    else {
        return;
    };
    if typed_on_command_line(matches, "check", "target") && stack_checks.is_empty() {
        Cli::command()
            .error(
                clap::error::ErrorKind::MissingRequiredArgument,
                "the argument '--target <TARGET>' requires '--stack-checks <STACK_CHECKS>'",
            )
            .exit();
    }
}

/// `verify --recorded-list` replaces the list, so an explicit list option
/// conflicts with it. `EB_PIPELINE_LIST` is exported for a whole run and is
/// only a fallback: the recorded path wins over it, as it does in
/// `eb-retry-list`.
fn refuse_list_with_recorded_list(cli: &Cli, matches: &ArgMatches) {
    let Cmd::Verify {
        list: Some(_),
        recorded_list: true,
        ..
    } = &cli.command
    else {
        return;
    };
    if typed_on_command_line(matches, "verify", "list") {
        Cli::command()
            .error(
                clap::error::ErrorKind::ArgumentConflict,
                "the argument '--list <LIST>' cannot be used with '--recorded-list'",
            )
            .exit();
    }
}

fn main() {
    if std::process::id() == 1 {
        eb_pipeline::guest::pid1();
    }
    let matches = match Cli::command().try_get_matches() {
        Ok(matches) => matches,
        Err(error) => match error.kind() {
            clap::error::ErrorKind::DisplayHelp | clap::error::ErrorKind::DisplayVersion => {
                let text = error.to_string();
                if let Err(message) = util::write_stdout_checked(text.as_bytes()) {
                    log("ERROR", "main", "-", &message);
                    std::process::exit(exit::FAILED);
                }
                std::process::exit(exit::OK);
            }
            _ => error.exit(),
        },
    };
    let cli = Cli::from_arg_matches(&matches).unwrap_or_else(|error| error.exit());
    refuse_target_without_checks(&cli, &matches);
    refuse_list_with_recorded_list(&cli, &matches);
    let r = match &cli.command {
        Cmd::Check {
            site,
            lists_dir,
            probe_tools,
            list,
            target,
            stack_checks,
            check_from_commit,
            easyconfigs_repo,
            easyblocks_repo,
            easybuild_version,
            gap,
            licences,
            installed,
            built_sources,
            write_built_sources,
        } => {
            let fc = check_from_commit.then(|| {
                (
                    list.as_deref().expect("--list with --check-from-commit"),
                    from_commit::Options {
                        easyconfigs_repo: easyconfigs_repo.as_deref(),
                        easyblocks_repo: easyblocks_repo.as_deref(),
                        easybuild_version: easybuild_version.as_deref(),
                    },
                )
            });
            cmd_check(
                site.as_deref(),
                lists_dir.as_deref(),
                *probe_tools,
                list.as_deref(),
                target.as_deref(),
                stack_checks,
                OptInChecks {
                    from_commit: fc,
                    gap,
                    licences: *licences,
                    installed: installed.as_deref(),
                    built_sources: (*built_sources || *write_built_sources)
                        .then_some(*write_built_sources),
                },
            )
        }
        Cmd::Schema => write_stdout_text(&schema::reference()).map(|()| exit::OK),
        Cmd::Init {
            template,
            list,
            out,
            hints,
        } => cmd_init(template.as_deref(), *list, out.as_deref(), *hints),
        Cmd::Explain {
            site,
            target,
            build_type,
            format,
        } => cmd_explain(site, target.as_deref(), build_type.as_deref(), *format),
        Cmd::Targets { site, format } => cmd_targets(site, *format),
        Cmd::Status {
            site,
            target,
            last,
            problems_only,
            format,
        } => cmd_status(site, target.as_deref(), *last, *problems_only, *format),
        Cmd::Metrics { result, format } => cmd_metrics(result, *format),
        Cmd::Plan {
            common,
            out,
            shard_plan,
        } => cmd_plan_or_run(
            common,
            Mode {
                out: out.as_deref(),
                result: None,
                plan_out: None,
                metrics_file: None,
                shard_plan: shard_plan.as_deref(),
                dry: false,
                is_run: false,
                oom_node: None,
                resume_result: None,
            },
        ),
        Cmd::Run {
            common,
            result,
            plan_out,
            metrics_file,
            shard_plan,
            dry_run,
            oom_preflight: _,
            node,
            summary,
            resume_result,
            verify_install,
            check_licences,
            check_built_sources,
        } => 'run: {
            if let Some(refused) = run_gates(
                &common.site,
                *verify_install,
                *check_licences,
                *check_built_sources,
            ) {
                break 'run Ok(refused);
            }
            let before = result.as_deref().map(file_identity);
            let code = cmd_plan_or_run(
                common,
                Mode {
                    out: None,
                    result: result.as_deref(),
                    plan_out: plan_out.as_deref(),
                    metrics_file: metrics_file.as_deref(),
                    shard_plan: shard_plan.as_deref(),
                    dry: *dry_run,
                    is_run: true,
                    oom_node: node.as_deref(),
                    resume_result: resume_result.as_deref(),
                },
            );
            // Only a result this run wrote has rows: one a run refused
            // before it wrote anything left in place is an earlier run's.
            if let (Some(summary), Some(result)) = (summary, result) {
                let now = file_identity(result);
                if now.is_some() && Some(now) != before {
                    append_summary(result, summary);
                }
            }
            code
        }
        Cmd::Verify {
            site,
            list,
            recorded_list,
            target,
            build_type,
            from,
        } => cmd_verify(
            site,
            list.as_deref(),
            *recorded_list,
            target,
            build_type,
            from,
        ),
        Cmd::Watch {
            site,
            target,
            build_type,
            run_id,
            log_stamp,
            dry_run,
            adopt,
            plan_out,
            result,
        } => cmd_watch(&WatchArgs {
            site,
            target,
            build_type,
            run_id: run_id.as_deref(),
            log_stamp: log_stamp.as_deref(),
            dry_run: *dry_run,
            adopt: *adopt,
            plan_out: plan_out.as_deref(),
            result: result.as_deref(),
        }),
        Cmd::Audit {
            site,
            target,
            findings,
            cve,
            strict,
            out_dir,
        } => cmd_audit(site, target, findings.as_deref(), cve, *strict, out_dir),
        Cmd::Closure { command } => cmd_closure(command),
        Cmd::Install {
            site,
            verify,
            tools,
        } => cmd_install(site, *verify, tools),
        Cmd::Completions { shell, out_dir } => cmd_completions(*shell, out_dir),
        Cmd::AnchorHold { script: _ } => eb_pipeline::anchor::wait_forever(),
        Cmd::Man { out_dir } => cmd_man(out_dir),
        Cmd::Exec { step } => Ok(cmd_exec(step)),
        Cmd::RunBatch { spec, report } => eb_pipeline::batch::execute(spec, report),
    };
    let code = match r {
        Ok(c) => c,
        Err(f) => {
            log("ERROR", "main", "-", &f.msg);
            f.code
        }
    };
    std::process::exit(code);
}

/// Leave `run` the environment the site file names: the variables of `keep`
/// that the job set, and the values of `set`. Everything else goes, so no
/// command the run starts depends on what the job happened to inherit.
/// Runs before any thread starts, as `std::env::remove_var` requires.
fn name_the_environment(
    site: &str,
    keep: &[String],
    set: &std::collections::BTreeMap<String, String>,
) {
    let removed: Vec<std::ffi::OsString> = std::env::vars_os()
        .map(|(k, _)| k)
        .filter(|k| !k.to_str().is_some_and(|k| keep.iter().any(|n| n == k)))
        .collect();
    for k in &removed {
        std::env::remove_var(k);
    }
    for (k, v) in set {
        std::env::set_var(k, v);
    }
    log(
        "INFO",
        "run",
        site,
        &format!(
            "environment named by the site file: {} kept, {} set, {} removed",
            keep.iter()
                .filter(|n| std::env::var_os(n).is_some())
                .count(),
            set.len(),
            removed.len()
        ),
    );
}

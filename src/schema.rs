//! Site file schema.
//!
//! Every struct is declared through `doc_struct!`, which emits the serde
//! struct and its field documentation from one declaration. The parser, the
//! `schema` reference and the documentation test all read the same table.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// One documented key of the site file.
#[derive(Debug, Clone, Copy)]
pub struct FieldDoc {
    /// The key, as the site file spells it.
    pub key: &'static str,
    /// The type of its value: `string`, `integer`, `table`, `array of string`
    /// and the like.
    pub ty: &'static str,
    /// The default, as the reference prints it; empty when it prints none.
    pub default: &'static str,
    /// Whether the site file must set the key.
    pub required: bool,
    /// What the key means; also the field's rustdoc.
    pub doc: &'static str,
}

macro_rules! doc_struct {
    (
        $(#[$m:meta])*
        $name:ident {
            $( $(#[$fm:meta])* $f:ident : $t:ty => ($ty:expr, $def:expr, $req:expr, $doc:expr) ),* $(,)?
        }
    ) => {
        $(#[$m])*
        #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
        #[serde(deny_unknown_fields)]
        pub struct $name {
            $( $(#[$fm])* #[doc = $doc] pub $f: $t, )*
        }
        impl $name {
            /// The documentation of every key of this table, in declaration
            /// order.
            pub const FIELDS: &'static [FieldDoc] = &[
                $( FieldDoc { key: stringify!($f), ty: $ty, default: $def, required: $req, doc: $doc } ),*
            ];
        }
    };
}

/// `site.env_overrides`: which `EB_PIPELINE__*` variables may set a value
/// over the site file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum EnvOverrides {
    /// `"all"`, every key, or `"none"`.
    Mode(String),
    /// The keys a variable may set, each as a dotted path such as
    /// `filesystems.scratch`.
    Keys(Vec<String>),
}

fn d_env_overrides() -> EnvOverrides {
    EnvOverrides::Mode("all".into())
}

fn yes() -> bool {
    true
}
fn d_template() -> String {
    "{project}-{build}-{phase}".into()
}
fn d_lock_kind() -> String {
    "flock".into()
}
fn d_attempts() -> u32 {
    5
}
fn d_wait() -> u64 {
    60
}
fn d_max_wait() -> u64 {
    600
}
fn d_one() -> u32 {
    1
}
/// How `cpu-prerequisites` and `prelude` lines share scheduler allocations.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PreludeBatching {
    /// Group each independent dependency wave from `plan.json` into one allocation.
    #[default]
    Waves,
    /// Run all waves of a prelude unit inside one allocation with wave barriers.
    Unit,
    /// Keep one scheduler allocation per line.
    Line,
}

fn d_unsharded() -> i32 {
    3
}
fn d_backend() -> String {
    "auto".into()
}
fn d_lock_timeout() -> u64 {
    600
}
fn d_route_kind() -> String {
    "none".into()
}
fn d_sep() -> String {
    ",".into()
}
fn d_all() -> String {
    "all".into()
}
fn d_route_phases() -> Vec<String> {
    vec!["build".into()]
}
fn d_single() -> String {
    "single".into()
}
fn d_ro_value() -> String {
    "1".into()
}
fn d_job_env() -> String {
    "SLURM_JOB_ID".into()
}
fn d_cpu_var() -> String {
    "EESSI_SOFTWARE_SUBDIR_OVERRIDE".into()
}
fn d_accel_var() -> String {
    "EESSI_ACCELERATOR_TARGET_OVERRIDE".into()
}
fn d_sidecar() -> String {
    "rfc9162-sidecar".into()
}
fn d_closure_format() -> String {
    "tar.zst".into()
}

doc_struct! {
    /// A sibling tool: binary and minimum version.
    ToolSpec {
        bin: Option<String> => ("string", "the tool's own name, looked up on PATH", false,
            "Executable path or name."),
        min_version: Option<String> => ("string", "none", false,
            "Minimum version as dotted numbers. The tool's `--version` output is probed and a lower version stops the run with exit 2 before any work."),
    }
}

doc_struct! {
    /// Sibling tool table.
    Tools {
        eb_stack: Option<ToolSpec> => ("table", "bin eb-stack", false,
            "eb-stack, called for `stack shard`, `stack admit`, `stack sbom` and offline-bundle planning. With `[resume]` enabled, `run` also calls `stack order --hashes-out` and may call `stack shard` for restart boundaries. With `[attest]` enabled, `plan` and `run` call `stack order` and may call `recipe easyblock`."),
        eb_keep_logs: Option<ToolSpec> => ("table", "bin eb-keep-logs", false,
            "eb-keep-logs, called for `failed` and `rotate`."),
        eb_staged_rebuild: Option<ToolSpec> => ("table", "bin eb-staged-rebuild", false,
            "eb-staged-rebuild, called for lines that rebuild a live install."),
        eb_local: Option<ToolSpec> => ("table", "bin eb-local", false,
            "eb-local, called by `closure publish` and `closure verify`."),
        eb_where: Option<ToolSpec> => ("table", "bin eb-where", false,
            "eb-where, called when `[inventory]` is enabled to emit signed per-shard module inventories for `eb-stack where`."),
    }
}

doc_struct! {
    /// Site identity.
    SiteInfo {
        name: String => ("string", "", true, "Site label used in receipts and job names."),
        project: Option<String> => ("string", "site.name", false,
            "Value of the `{project}` placeholder in `scheduler.job_name_template`."),
        build_account: Option<String> => ("string", "none", false,
            "Account that owns installs; informational, exported as EB_PIPELINE_BUILD_ACCOUNT."),
        default_group: Option<String> => ("string", "none", false,
            "Default unix group of installs; exported as EB_PIPELINE_DEFAULT_GROUP."),
        stack_generation: Option<String> => ("string", "none", false,
            "Label of the software generation; not interpreted."),
        #[serde(default = "d_env_overrides")]
        env_overrides: EnvOverrides => ("string or array of string", "all", false,
            "Which `EB_PIPELINE__SECTION__KEY` variables may set a value over this file: `all`, `none`, or an array of the keys that may be set, each a dotted path such as `filesystems.scratch`. It is read from the file, and no variable sets it. A variable that it does not allow is not ignored: every command that reads the site file exits 2 and names it."),
        tools: Option<Tools> => ("table", "all tools looked up on PATH, no minimum version", false,
            "Tool binaries and minimum versions, `[site.tools.<tool>]`."),
    }
}

doc_struct! {
    /// How a phase becomes a job.
    Scheduler {
        kind: String => ("string", "", true,
            "`slurm` (phases launch through `launch`) or `local` (phases run directly, phase arguments ignored)."),
        #[serde(default)]
        launch: String => ("string", "none", false,
            "Launch command for `slurm`, its program by absolute path; required with `slurm`. No program is looked up on PATH."),
        #[serde(default)]
        common_args: Vec<String> => ("array of string", "[]", false,
            "Arguments added to every launch line, before the per-phase arguments."),
        #[serde(default)]
        env: BTreeMap<String, String> => ("table of string", "{}", false,
            "Environment exported to every phase."),
        #[serde(default = "d_template")]
        job_name_template: String => ("string", "{project}-{build}-{phase}", false,
            "Job name. Placeholders: {project}, {build}, {phase}, {target}."),
        sbatch: Option<String> => ("string", "none", false,
            "Absolute path of Slurm's sbatch, which submits the admission anchor; required with `admission.anchor`."),
        squeue: Option<String> => ("string", "none", false,
            "Absolute path of Slurm's squeue, which tells whether the anchor runs and, with `admission.live_jobs_user`, which jobs run; required with either."),
        scancel: Option<String> => ("string", "none", false,
            "Absolute path of Slurm's scancel, which cancels the anchor when the run ends; required with `admission.anchor`."),
    }
}

doc_struct! {
    /// Launch arguments per phase role.
    PhaseArgs {
        plan: Option<String> => ("string", "none", false,
            "Launch arguments of the planning phase (`stack shard`), split on whitespace with quotes honoured."),
        build: Option<String> => ("string", "none", false,
            "Launch arguments of build phases."),
        short: Option<String> => ("string", "none", false,
            "Launch arguments of short phases: admission, source prefetch, log handling."),
        cpu: Option<String> => ("string", "none", false,
            "Launch arguments of CPU-only prerequisite builds; the target's `route` wraps these. Without them, the build role's."),
        cache: Option<String> => ("string", "none", false,
            "Launch arguments of the module cache phase when a cache entry sets none."),
    }
}

doc_struct! {
    /// Wrapper for CPU phases on a host that is not native to the target.
    Route {
        #[serde(default = "d_route_kind")]
        kind: String => ("string", "none", false, "`none` or `command`."),
        command: Option<String> => ("string", "none", false,
            "Wrapper command placed before the launch line of CPU-role phases; required for kind `command`."),
        #[serde(default)]
        args: Vec<String> => ("array of string", "[]", false,
            "Argument templates placed after `command`. When present, a `--` follows them and the phase command comes after it. Placeholders: {phase_dir}, {log_dir}, {work_dir}, {target}, {phase}, {runtime_root}, {shares_ro}, {shares_rw}. {phase_dir} is `<log_dir>/<phase>` and is created before the command starts; {work_dir} is the target's `filesystems.build_path`; the share placeholders join the rendered lists with `:`."),
        #[serde(default)]
        env: BTreeMap<String, String> => ("table of string", "{}", false,
            "Environment exported to the routed command; values accept the same placeholders as `args`."),
        runtime_root: Option<String> => ("string", "none", false,
            "Root of the route's runtime; exported as EB_PIPELINE_ROUTE_RUNTIME_ROOT and available as {runtime_root}."),
        #[serde(default)]
        shares_ro: Vec<String> => ("array of string", "[]", false,
            "Paths shared read-only into the route; placeholders {phase_dir}, {log_dir}, {work_dir}, {target}, {phase} allowed, as in `args`. Exported joined with `:` as EB_PIPELINE_ROUTE_SHARES_RO."),
        #[serde(default)]
        shares_rw: Vec<String> => ("array of string", "[]", false,
            "Paths shared read-write into the route; same placeholders as `shares_ro`. Exported as EB_PIPELINE_ROUTE_SHARES_RW."),
        receipt_digest_env: Option<String> => ("string", "none", false,
            "Name of an environment variable that holds a receipt digest. `run` refuses with exit 78 when it is unset or empty and passes the value to the routed command as EB_PIPELINE_ROUTE_RECEIPT_DIGEST; `plan` shows `${NAME}`."),
        #[serde(default = "d_route_phases")]
        phases: Vec<String> => ("array of string", "[\"build\"]", false,
            "Phases whose CPU-role commands go through the route: `build`, `sources`."),
    }
}

doc_struct! {
    /// Per-target line selection by a build list option.
    Select {
        option: String => ("string", "", true,
            "Long option that carries the selection on a build list line, leading dashes included: `option = \"--name\"` reads `--name=a,b` or `--name a,b`."),
        value: String => ("string", "", true, "This target's token in the option's value list."),
        #[serde(default)]
        aliases: Vec<String> => ("array of string", "[]", false,
            "Further tokens that name this target, such as the name of a group it belongs to. A line that lists any of them, or `value`, is planned for the target."),
        exclude_option: Option<String> => ("string", "none", false,
            "Long option that leaves a line out, leading dashes included: a line that lists `value` or an alias under it is not planned for this target, whatever `option` says. Read with the same `separator` and removed with `strip`."),
        #[serde(default = "d_sep")]
        separator: String => ("string", ",", false, "Separator between tokens in the option's value."),
        #[serde(default = "d_all")]
        when_absent: String => ("string", "all", false,
            "`all` plans a line that lacks the option for this target; `none` skips it."),
        #[serde(default)]
        strip: bool => ("boolean", "false", false,
            "Remove the option from the line before `eb` is called."),
    }
}

doc_struct! {
    /// Hardware identity of a target.
    Hardware {
        vendor_id: Option<String> => ("string", "none", false, "CPU vendor id."),
        cpu_family: Option<u32> => ("integer", "none", false, "CPU family."),
        model: Option<u32> => ("integer", "none", false, "CPU model."),
    }
}

doc_struct! {
    /// Per build type override of a target.
    BuildTypeOverride {
        eb_optarch: Option<String> => ("string", "target value", false,
            "EASYBUILD_OPTARCH for this build type."),
        max_parallel: Option<u32> => ("integer", "target value", false,
            "EASYBUILD_MAX_PARALLEL for this build type."),
    }
}

doc_struct! {
    /// One node type.
    Target {
        name: String => ("string", "", true, "Target name; unique across the file."),
        #[serde(default)]
        build_lists: Vec<String> => ("array of string", "[]", false,
            "Names of build list files that belong to this target; checked against `--lists-dir`."),
        eb_optarch: Option<String> => ("string", "none", false, "EASYBUILD_OPTARCH."),
        max_parallel: Option<u32> => ("integer", "none", false, "EASYBUILD_MAX_PARALLEL."),
        cuda_compute_capabilities: Option<String> => ("string", "none", false,
            "EASYBUILD_CUDA_COMPUTE_CAPABILITIES."),
        cpu_target: Option<String> => ("string", "none", false,
            "CPU software subdirectory in EESSI form (`x86_64/amd/zen4`, `aarch64/neoverse_v1`), exported through `modules.eessi.cpu_override_var`."),
        accel_target: Option<String> => ("string", "none", false,
            "Accelerator subdirectory in EESSI form (`accel/nvidia/cc90`, `accel/amd/gfx90a`), exported through `modules.eessi.accel_override_var`; empty means none."),
        site_prefix: Option<String> => ("string", "none", false,
            "Install prefix of the target; EASYBUILD_INSTALLPATH and EESSI_SITE_SOFTWARE_PREFIX. Falls back to `filesystems.install_root`. With `modules.eessi.site_install`, EESSI-extend replaces EASYBUILD_INSTALLPATH when it loads; `explain` shows its path as `install_note`."),
        software_root: Option<String> => ("string", "<install prefix>/software", false,
            "Live software root of the target; passed to eb-staged-rebuild `--software`. With `modules.eessi.site_install` a staged rebuild takes the software tree EasyBuild installs into on the build node instead, under the path EESSI-extend sets."),
        modules_root: Option<String> => ("string", "<install prefix>/modules", false,
            "Live modules root of the target; passed to eb-staged-rebuild `--modules` and searched for installed modules at `<modules_root>/all/<Name>/<version>[.lua]`. With `modules.eessi.site_install` a staged rebuild takes the module tree EasyBuild installs into on the build node instead, under the path EESSI-extend sets."),
        staged: Option<bool> => ("boolean", "rebuild.staged", false,
            "Overrides `rebuild.staged` for this target."),
        ledger_config: Option<String> => ("string", "rebuild.ledger_config", false,
            "Overrides `rebuild.ledger_config` for this target. A ledger configuration names one `target`, so two targets that take staged rebuilds cannot share one."),
        #[serde(default)]
        default: bool => ("boolean", "false", false, "Marks the default target of the site; informational."),
        phases: Option<PhaseArgs> => ("table", "phase_defaults", false,
            "Overrides of `[phase_defaults]` for this target."),
        route: Option<Route> => ("table", "none", false, "CPU phase wrapper."),
        select: Option<Select> => ("table", "none", false,
            "Per-line target selection; without it every line is planned for every target."),
        hardware: Option<Hardware> => ("table", "none", false,
            "Hardware identity of the target's build nodes; exported only when `cpu_hardware` is set."),
        cpu_hardware: Option<Hardware> => ("table", "none", false,
            "Hardware identity of the nodes that build CPU-role units. When set, the source prefetch and build commands of each line export a class as EB_PIPELINE_HW_VENDOR_ID, EB_PIPELINE_HW_CPU_FAMILY and EB_PIPELINE_HW_MODEL: `cpu_hardware` for a line of a CPU-role unit, `hardware` for the rest. No other command exports them."),
        fetch_profile: Option<toml::Table> => ("table", "none", false,
            "Free-form table passed to source prefetch commands as EB_PIPELINE_FETCH_PROFILE, serialised as JSON with sorted keys."),
        #[serde(default)]
        package_env: BTreeMap<String, BTreeMap<String, String>> => ("table of tables", "{}", false,
            "Environment per package name for this target, `[targets.package_env.<Name>]`; per key it wins over `modules.package_env`."),
        #[serde(default)]
        build_types: BTreeMap<String, BuildTypeOverride> => ("table of tables", "{}", false,
            "Per build type overrides, `[targets.build_types.<name>]`."),
    }
}

doc_struct! {
    /// Paths.
    Filesystems {
        scratch: String => ("string", "", true, "Scratch root."),
        tmp: String => ("string", "", true,
            "EASYBUILD_TMPDIR. `{job_dir}` stands for `job_dir`, which gives each job a directory of its own."),
        build_path: String => ("string", "", true,
            "EASYBUILD_BUILDPATH. `{target}` expands to the target name, which gives each target a build directory of its own, and `{job_dir}` stands for `job_dir`, which gives each job one; no other placeholder is allowed."),
        job_dir: Option<String> => ("string", "none", false,
            "A directory that each Slurm job has to itself on its node, such as the node-local mount a prolog makes: `{job}` is the job id, which it must hold, and `{user}` the job's user. Each command resolves `{job_dir}` in `build_path` and `tmp` inside its job, from SLURM_JOB_ID and SLURM_JOB_USER (no user database is read), and exits 1 before it starts when the job has no such directory that its user owns and can write to, or when the name is a symbolic link. Needs `scheduler.kind = \"slurm\"`."),
        #[serde(default)]
        source_paths: Vec<String> => ("array of string", "[]", false,
            "EASYBUILD_SOURCEPATH and EASYBUILD_SOURCEPATH_DATA entries, joined with `:`. EasyBuild looks for a source in every entry and downloads a missing one into the first; `{target}` expands to the target name, so `{target}` in the first entry gives each target a download directory of its own. A data file uses that same directory. No other placeholder is allowed."),
        install_root: String => ("string", "", true, "EASYBUILD_INSTALLPATH unless a target sets `site_prefix`."),
        #[serde(default = "d_single")]
        export_install_vars: String => ("string", "single", false,
            "`single` exports EASYBUILD_INSTALLPATH; `split` exports EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES from the target's software and modules roots instead."),
        log_root: String => ("string", "", true,
            "Root of per-run log directories, `<log_root>/<log-stamp>/<target>/`."),
        shard_dir: Option<String> => ("string", "<scratch>/shards", false,
            "Output directory of `stack shard`; one subdirectory per run id."),
        #[serde(default)]
        read_only_installdir: bool => ("boolean", "false", false, "EASYBUILD_READ_ONLY_INSTALLDIR."),
        #[serde(default = "d_ro_value")]
        read_only_installdir_value: String => ("string", "1", false,
            "Value exported as EASYBUILD_READ_ONLY_INSTALLDIR when `read_only_installdir` is set."),
        configs_repo: Option<String> => ("string", "none", false, "Exported as EB_PIPELINE_CONFIGS_REPO; EasyBuild refuses an EASYBUILD_ variable that is not one of its options."),
    }
}

doc_struct! {
    /// What a build list line may carry.
    ListPolicy {
        allowed_options: Option<Vec<String>> => ("array of string", "none", false,
            "The options a build list line, or the `options` of an easystack entry, may carry, each with its leading dashes: `[\"--rebuild\", \"-f\", \"--force\"]`. A word matches as `NAME` or `NAME=VALUE` with exactly a listed `NAME`; an abbreviation that EasyBuild would complete is a different name. A line with any other option, with `--`, or with a second word that is not an option, is refused with exit 78 before any command starts, so a value is written `NAME=VALUE`. An empty array allows no option. The options that the pipeline adds, a `targets.select` option that `strip` removes, and `sources.extra_args` are not checked. Absent, every word of a line reaches `eb`."),
        #[serde(default)]
        refuse_written: Vec<String> => ("array of string", "[]", false,
            "Options a line may not carry as it is written in the build list, though `allowed_options` lists them for what the pipeline adds: with `[\"-f\", \"--force\"]` a forced build comes only from `run --force`, which adds `-f` to the lines it names for one run, never from a flag left in the list. `plan` and `run` refuse a line written with one with exit 78 before any command starts. Names match as in `allowed_options`."),
        easyconfig_trees: Option<Vec<String>> => ("array of string", "none", false,
            "When set, the easyconfig of a line is a file name without a directory, which EasyBuild finds on its robot path, or an absolute path without `..` under one of these absolute directories, compared as text. Any other is refused with exit 78 before any command starts. An empty array allows file names only. Absent, any path is accepted."),
        #[serde(default)]
        require_module: bool => ("boolean", "false", false,
            "Set true to count a line whose command exited 0 as built only when its module file is there afterwards: `<modules_root>/all/<Name>/<version>.lua`, or that name without `.lua`, the file a staged rebuild looks for. Without it the line is `failed`, with exit code 0 and a note, as after `--dry-run`, `--stop` or `--fetch` on the line. A dry run checks nothing. Needs easyconfig file names of the form `Name-version.eb` and a module naming scheme that writes that file."),
    }
}

doc_struct! {
    /// Inode admission before a build unit starts.
    Admission {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        #[serde(default)]
        required: bool => ("boolean", "false", false,
            "When true, a missing quota source (`quota_gpfs` or `quota_json`) or `reservations` refuses the run with exit 78. When false, the phase is skipped as not configured."),
        quota_gpfs: Option<String> => ("string", "none", false,
            "GPFS file system whose user inode quota `stack admit` reads with `mmlsquota -u USER -Y FS`, without a shell: `stack admit --quota-gpfs`. Needs `quota_user`, and eb-stack 0.16.0 or later."),
        quota_user: Option<String> => ("string", "none", false,
            "The account whose quota is read: `stack admit --quota-user`."),
        mmlsquota: Option<String> => ("string", "none", false,
            "Absolute path of GPFS's mmlsquota: `stack admit --mmlsquota`. Required with `quota_gpfs`."),
        quota_json: Option<String> => ("string", "none", false,
            "A file that holds the quota as JSON, which something else keeps current: `stack admit --quota-json`. Not with `quota_gpfs`."),
        live_jobs_user: Option<String> => ("string", "none", false,
            "The account whose running jobs count: inside its lock `stack admit` runs `scheduler.squeue --all -h -t RUNNING -u USER -o %i:%j`, without a shell: `stack admit --live-jobs-user`. Without it every other job's reservation counts, including those of jobs that ended without removing theirs; `check` warns. Needs eb-stack 0.16.0 or later."),
        #[serde(default)]
        live_jobs_skip: Vec<String> => ("array of string", "[]", false,
            "Job name prefixes whose jobs do not count as live, such as the phase jobs of a run whose anchor job holds their reservation: `stack admit --live-jobs-skip`, once each."),
        quota_cmd: Option<String> => ("string", "none", false,
            "Removed in 0.11.0: a shell command line, which eb-pipeline no longer has run. `check` refuses it; set `quota_gpfs` and `quota_user`, or `quota_json`."),
        live_jobs_cmd: Option<String> => ("string", "none", false,
            "Removed in 0.11.0: a shell command line, which eb-pipeline no longer has run. `check` refuses it; set `live_jobs_user` and `live_jobs_skip`."),
        lock: Option<String> => ("string", "none", false, "Lock file shared by all admission controllers; `run` also takes it to remove the job's reservation."),
        #[serde(default = "d_lock_kind")]
        lock_kind: String => ("string", "flock", false, "`flock` or `posix`; must match the other lock holders."),
        reservations: Option<String> => ("string", "none", false, "Directory of reservations."),
        margin: Option<u64> => ("integer", "tool default", false, "Inodes kept free."),
        unknown_reserve: Option<u64> => ("integer", "0", false,
            "Inodes counted per live job that has no reservation record (`stack admit --unknown-reserve`)."),
        default_footprint: Option<u64> => ("integer", "none", false,
            "Inode footprint of a unit when the shard plan gives none. Required when admission is enabled; `check` exits 2 without it."),
        #[serde(default = "d_job_env")]
        job_id_env: String => ("string", "SLURM_JOB_ID", false,
            "Environment variable that holds the scheduler job id at run time. `run` refuses with exit 78 before any build when it is unset or not a positive integer without a leading zero; `plan` shows `${NAME}`."),
        quota_total: Option<u64> => ("integer", "none", false,
            "Planning cap, passed to `stack shard --inode-quota`."),
        footprints: Option<String> => ("string", "none", false,
            "footprints.json for `stack shard --inode-footprints`."),
        line_overhead: Option<u64> => ("integer", "tool default", false,
            "Inodes per build list line beyond its build tree."),
        #[serde(default = "d_attempts")]
        attempts: u32 => ("integer", "5", false, "Admission attempts before the run is refused."),
        #[serde(default = "d_wait")]
        wait_seconds: u64 => ("integer", "60", false,
            "Seconds before the second attempt; doubles on each further attempt."),
        #[serde(default = "d_max_wait")]
        max_wait_seconds: u64 => ("integer", "600", false, "Upper bound of the wait between attempts."),
        #[serde(default)]
        anchor: Vec<String> => ("array of string", "[]", false,
            "`sbatch` arguments of a job that `run` holds for the whole run, so that the run's reservations carry a job id that lives as long as the run: before any phase, `run` submits it (its batch script is `#!EB-PIPELINE anchor-hold`, no shell), waits until it runs, puts its id in `job_id_env`, and cancels it when the run ends. A dry run submits none."),
        #[serde(default = "d_anchor_wait")]
        anchor_wait_seconds: u64 => ("integer", "3600", false,
            "How long `run` waits for the anchor job to start before it refuses with 78."),
    }
}

doc_struct! {
    /// Shard planning.
    Shards {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        #[serde(default = "d_one")]
        count: u32 => ("integer", "1", false,
            "Most shards to plan. A count below 2 skips the phase and builds the list as one unit."),
        #[serde(default = "d_unsharded")]
        planner_exit_unsharded: i32 => ("integer", "3", false,
            "Exit code of `stack shard` that means the plan was built unsharded; the run continues unsharded."),
        #[serde(default)]
        lift_cpu_prerequisites: bool => ("boolean", "false", false,
            "Passes `--lift-cpu-prerequisites` to `stack shard`."),
        #[serde(default)]
        easyconfigs: Vec<String> => ("array of string", "[]", false,
            "Robot path trees for `stack shard --easyconfigs`; at least one is required when the phase is active."),
        weights: Option<String> => ("string", "none", false, "Build time table for `stack shard --weights`."),
        #[serde(default)]
        installed_modules_dirs: Vec<String> => ("array of string", "[]", false,
            "Unique module trees counted as installed, `--installed-modules-dir`. `run` leaves out a tree that does not exist yet, with a WARN."),
        #[serde(default)]
        installed_modules_dirs_from_env: Vec<String> => ("array of string", "[]", false,
            "Unique environment variables whose colon-separated values are appended to `installed_modules_dirs` at run time; `run` refuses with exit 78 when one is unset, an empty value adds nothing, and `plan` shows `${NAME}`."),
        #[serde(default)]
        easyconfigs_from_env: Vec<String> => ("array of string", "[]", false,
            "Unique environment variables whose colon-separated values are appended to `easyconfigs` at run time, as `installed_modules_dirs_from_env` is to its key."),
        easyconfigs_repo: Option<String> => ("string", "none", false,
            "An easybuild-easyconfigs repository holding the commits of `--from-commit` lines: `stack shard --easyconfigs-repo` with `--materialize`. Needs `build_robot_paths_from_env`."),
        #[serde(default)]
        build_robot_paths_from_env: Vec<String> => ("array of string", "[]", false,
            "Unique environment variables whose colon-separated values are EasyBuild's robot paths on the build host, in EasyBuild's order: `stack shard --build-robot-path`, once each, with `easyconfigs_repo`."),
        easyconfigs_url: Option<String> => ("string", "none", false,
            "Where `easyconfigs_repo` comes from: before `stack shard` runs, the shard phase clones it from here when it is missing (blobless, `easyconfigs_branch` only) and fetches each commit a `--from-commit` line pins that it lacks, under a lock on `<easyconfigs_repo>.lock`. A pin that is not a full 40-digit commit stops the phase with 78. Needs `easyconfigs_repo`."),
        #[serde(default)]
        easyconfigs_fallback_urls: Vec<String> => ("array of string", "[]", false,
            "Where to fetch a pinned commit that `easyconfigs_url` does not have, in order."),
        #[serde(default = "d_easyconfigs_branch")]
        easyconfigs_branch: String => ("string", "develop", false,
            "The branch a new clone of `easyconfigs_url` takes."),
        git: Option<String> => ("string", "none", false,
            "Absolute path of the git program the shard phase clones and fetches `easyconfigs_repo` with; required with `easyconfigs_url`. It runs without the host's system and global git configuration."),
        #[serde(default)]
        planning_module_dirs: Vec<String> => ("array of string", "[]", false,
            "Installed module trees read in the shard phase's own environment, with its modules loaded: `${NAME}` is the variable's value there. A tree whose variable is unset or empty, or that is not a directory, is left out; an entry that ends in `/modules` stands for its `all` tree."),
        #[serde(default)]
        planning_modulepath_match: Vec<String> => ("array of string", "[]", false,
            "Patterns, as fnmatch(3) reads them (`*` matches `/` too), for the `MODULEPATH` entries of the shard phase's environment that are installed module trees, as `planning_module_dirs` are."),
        #[serde(default)]
        planning_robot_paths: bool => ("boolean", "false", false,
            "Read EasyBuild's robot paths with `eb --show-config` in the shard phase's environment: appended to `easyconfigs` last first (the last tree wins in `stack shard`, the first in EasyBuild), and with `easyconfigs_repo` given to `--build-robot-path` in EasyBuild's order."),
        #[serde(default)]
        prelude_batching: PreludeBatching => ("string", "waves", false,
            "How `cpu-prerequisites` and `prelude` lines share scheduler allocations: `waves` (default) groups each independent dependency wave from `plan.json` into one allocation (or all lines of the unit into one allocation when `plan.json` omits `waves`); `unit` runs all waves of a prelude unit inside one allocation with wave barriers between waves; `line` keeps one allocation per line."),
        #[serde(default)]
        prelude_max_batch: u32 => ("integer", "0", false,
            "Maximum lines per grouped `cpu-prerequisites` or `prelude` allocation; `0` places no cap beyond the wave or unit boundary."),
        #[serde(default = "d_one")]
        prelude_concurrency: u32 => ("integer", "1", false,
            "Independent lines from the same dependency wave to build concurrently inside one grouped `cpu-prerequisites` or `prelude` allocation. Values above `1` divide `EASYBUILD_PARALLEL` across concurrent builds and isolate `EASYBUILD_BUILDPATH` per line; clamped to `1` when `plan.json` omits `waves`."),
    }
}

doc_struct! {
    /// One local test or runtime asset added to an offline bundle.
    OfflineAsset {
        path: String => ("string", "", true,
            "Local file to copy after its SHA-256 is checked."),
        url: String => ("string", "", true,
            "Upstream URL recorded in the bundle manifest."),
        sha256: String => ("string", "", true,
            "Expected lowercase SHA-256 of `path`."),
        consumer: String => ("string", "", true,
            "Test, package or command that consumes the asset."),
        local_name: Option<String> => ("string", "file name of path", false,
            "Portable name recorded in the manifest."),
    }
}

doc_struct! {
    /// One foreign package input inspected while an offline bundle is made.
    ForeignInput {
        source: String => ("string", "", true,
            "Foreign recipe or package metadata passed to `eb-stack package inspect --source`."),
        format: String => ("string", "", true,
            "Format passed to `eb-stack package inspect --format`."),
        toolchain: String => ("string", "", true,
            "Toolchain passed to `eb-stack package inspect --toolchain`."),
    }
}

doc_struct! {
    /// Source prefetch.
    Sources {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        #[serde(default = "yes")]
        prefetch: bool => ("boolean", "true", false,
            "Run `eb --fetch --robot` for every list line before building."),
        #[serde(default)]
        extra_args: Vec<String> => ("array of string", "[]", false,
            "Extra arguments for the prefetch command, after the line's own. `--disable-robot` drops `--robot`, so a line fetches its own sources only; a line's `--robot=PATH` moves to the front of `--robot-paths`."),
        alloc: Option<String> => ("string", "phase_defaults.short", false,
            "Launch arguments of each prefetch command, such as a partition meant for downloads and a time limit a large bundle's sources fit in; unset, those of the `short` role."),
        #[serde(default)]
        easyconfigs: Vec<String> => ("array of string", "[]", false,
            "Robot trees passed to `eb-stack stack order` and `stack files` when `--offline-bundle` is set."),
        #[serde(default)]
        assets: Vec<OfflineAsset> => ("array of table", "[]", false,
            "Local test and runtime assets copied into an offline bundle after their configured SHA-256 values are checked."),
        #[serde(default)]
        foreign: Vec<ForeignInput> => ("array of table", "[]", false,
            "Foreign package inputs inspected by `eb-stack package inspect` when an offline bundle is made."),
        #[serde(default)]
        offline_wrapper: Vec<String> => ("array of string", "[]", false,
            "Command and arguments placed before admission, build, check, cache, log and notification commands when `run --require-offline` is set. The wrapper must refuse network access and end with any separator it needs before the command."),
    }
}

doc_struct! {
    /// EESSI layer.
    Eessi {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to ignore the table."),
        #[serde(default)]
        site_install: bool => ("boolean", "false", false, "Exports EESSI_SITE_INSTALL=1."),
        bootstrap_modulepath: Option<String> => ("string", "none", false,
            "Exported as EESSI_SITE_BOOTSTRAP_MODULEPATH; the module wrapper puts it on MODULEPATH after module purge."),
        #[serde(default = "d_cpu_var")]
        cpu_override_var: String => ("string", "EESSI_SOFTWARE_SUBDIR_OVERRIDE", false,
            "Variable that carries the target's `cpu_target`."),
        #[serde(default = "d_accel_var")]
        accel_override_var: String => ("string", "EESSI_ACCELERATOR_TARGET_OVERRIDE", false,
            "Variable that carries the target's `accel_target`."),
        hooks_chain: Option<String> => ("string", "none", false,
            "EasyBuild hooks file that every prefetch and build command gets as `--hooks=`, in place of a line's own `--hooks`, whose file is exported as EB_SITE_HOOKS. A line's `--hooks` would otherwise replace the EESSI hooks that EESSI-extend sets; the chain file runs both."),
        accel_match: Option<String> => ("string", "none", false,
            "Text in an easyconfig's name, such as `-CUDA-`, that puts the line in the accelerator tree: with it, a target with an `accel_target` exports EESSI_ACCELERATOR_INSTALL=1 only for the lines whose easyconfig contains it, and the other lines install into the CPU tree. Without it, every line of such a target gets EESSI_ACCELERATOR_INSTALL=1."),
    }
}

doc_struct! {
    /// Settings a site adds to a module it does not build, one
    /// `[[modules.env]]` entry. The module cache projection writes them into
    /// the projected modulefile as `setenv` lines.
    ModuleEnv {
        module: String => ("string", "", true,
            "Module name glob, `Name/version` with `*` and `?`, matched against each module of the cache projection, such as `OpenMPI/*`."),
        provider: Option<String> => ("string", "none", false,
            "Projection provider key (`providers[].key` in the cache configuration) whose modules may match; without it, every provider."),
        reason: String => ("string", "", true,
            "Why the site adds the settings, one line, such as a ticket; written into the module as a comment."),
        set: BTreeMap<String, String> => ("table", "", true,
            "Variables the module sets, appended to its projected modulefile as `setenv` lines, so Lmod sets them on load and unsets them on unload, as for any line of the module."),
    }
}

doc_struct! {
    /// Environment modules.
    Modules {
        #[serde(default)]
        init: Vec<String> => ("array of string", "[]", false,
            "Modules loaded, in order, after `module purge` in every EasyBuild phase and around `stack shard`, one name per entry, without white space. May be empty."),
        #[serde(default)]
        unuse_path: bool => ("boolean", "false", false, "Clears MODULEPATH before the purge and before loading `init`, so the first `init` module needs an absolute path."),
        lmod_cmd: Option<String> => ("string", "none", false,
            "Lmod command, its `libexec/lmod`, that loads `init` on the node that runs a step, through Lmod's JSON interface (`lmod json load ...`); without it, the step's LMOD_CMD. Lmod 8.4 or later."),
        shell: Option<String> => ("string", "none", false,
            "Removed in 0.11.0 and refused: eb-pipeline runs no shell around a step; modules load through `lmod_cmd`."),
        shell_init: Option<String> => ("string", "none", false,
            "Removed in 0.11.0 and refused: nothing sources a file before a step. Set `lmod_cmd` for a job without LMOD_CMD, and `build_wrappers` for a command that wraps one line's build."),
        eessi: Option<Eessi> => ("table", "none", false, "EESSI site layer."),
        #[serde(default)]
        package_env: BTreeMap<String, BTreeMap<String, String>> => ("table of tables", "{}", false,
            "Environment per package name, `[modules.package_env.<Name>]`, exported for lines of that package."),
        #[serde(default)]
        env: Vec<ModuleEnv> => ("array of tables", "[]", false,
            "Settings for modules the site does not build, `[[modules.env]]`: passed to the cache finaliser as `projection.module_env` of its bound configuration (EB_PIPELINE_CACHE_MODULE_ENV), for the projection to write into the modules each entry matches."),
    }
}

impl Default for Modules {
    /// An absent `[modules]` table: no module loaded, no wrapper.
    fn default() -> Self {
        Modules {
            init: Vec::new(),
            unuse_path: false,
            lmod_cmd: None,
            shell: None,
            shell_init: None,
            eessi: None,
            package_env: BTreeMap::new(),
            env: Vec::new(),
        }
    }
}

doc_struct! {
    /// One module cache entry.
    CacheTarget {
        target: String => ("string", "", true, "Name of a `[[targets]]` entry."),
        config: String => ("string", "", true, "Cache configuration file; EB_PIPELINE_CACHE_CONFIG."),
        config_sha256: Option<String> => ("string", "none", false,
            "SHA-256 of `config`, 64 lowercase hex digits; required with `[caches] finalize`, which hands the finaliser a private copy with this digest."),
        alloc: Option<String> => ("string", "phase_defaults.cache", false, "Launch arguments of the cache phase."),
        init_module: Option<String> => ("string", "none", false, "EB_PIPELINE_CACHE_INIT_MODULE."),
        #[serde(default)]
        keep_env: Vec<String> => ("array of string", "[]", false,
            "Variables that loading the init module must leave as they were, with `[caches] finalize`; a change refuses the phase."),
    }
}

doc_struct! {
    /// A site test command, run after a clean build and before caches.
    Checks {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        command: Option<String> => ("string", "none", false,
            "Test command, split on whitespace with quotes honoured, run once on the short launch line after a clean build. Without it the phase is not configured."),
        #[serde(default = "d_when")]
        when: String => ("string", "clean", false,
            "`clean` runs after every clean build. `staged` runs only when the list rebuilds an installed module; otherwise the phase is not configured."),
    }
}

doc_struct! {
    /// Module caches, one finaliser per target.
    Caches {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        command: Option<String> => ("string", "none", false,
            "Cache writer, run once per run for the selected target with EB_PIPELINE_CACHE_* in the environment. Without it or `finalize` the phase is not configured."),
        #[serde(default)]
        finalize: Vec<String> => ("array of string", "[]", false,
            "Cache finaliser argv, in place of `command`, run through `exec cache-finalize`: module purge, the init module, `modules`, then the pinned configuration's private copy. `${NAME}` in a word expands from the environment after the loads; the program is an absolute path or starts with `${`."),
        bindings: Option<String> => ("string", "none", false, "EB_PIPELINE_CACHE_BINDINGS."),
        bindings_sha256: Option<String> => ("string", "none", false,
            "SHA-256 of `bindings`; required with `finalize` when `bindings` is set."),
        init_module: Option<String> => ("string", "none", false,
            "Default EB_PIPELINE_CACHE_INIT_MODULE for entries that set none."),
        #[serde(default)]
        modules: Vec<String> => ("array of string", "[]", false,
            "Modules `finalize` loads after the init module, in order."),
        #[serde(default)]
        targets: Vec<CacheTarget> => ("array of table", "[]", false, "`[[caches.targets]]` entries."),
    }
}

doc_struct! {
    /// Rotation limits.
    Rotate {
        compress_after_days: u32 => ("integer", "", true, "`eb-keep-logs rotate --compress-after`."),
        delete_after_days: Option<u32> => ("integer", "none", false,
            "`eb-keep-logs rotate --delete-after`; greater than compress_after_days."),
    }
}

doc_struct! {
    /// Log handling.
    Logs {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        #[serde(default = "yes")]
        keep_failed: bool => ("boolean", "true", false,
            "Run `eb-keep-logs failed` after a failed line, with EASYBUILD_OUTPUT_STYLE=basic so that `eb --last-log` prints the log path on one line."),
        rotate: Option<Rotate> => ("table", "none", false,
            "Run `eb-keep-logs rotate <log_root>` at the end of the run, with TZ=UTC: run directories are named in UTC. Only a run that ends with no other run under log_root live rotates: each run holds `<log_root>/.eb-pipeline-rotate.lock` shared, and rotates when it can take it alone. Where `eb-keep-logs --help` lists `--lock-timeout`, the rotate passes `--lock-timeout 0`, and while another rotate holds `<log_root>/.eb-keep-logs-rotate.lock` it changes nothing and exits 75, recorded as skipped."),
    }
}

doc_struct! {
    /// Staged rebuild.
    Rebuild {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the phase."),
        #[serde(default = "yes")]
        staged: bool => ("boolean", "true", false,
            "Route a line through `eb-staged-rebuild run` when it carries `--rebuild`, `-f` or `--force` as a whole option and its module is already installed. A target can override this with `staged`."),
        state_root: Option<String> => ("string", "tool default", false,
            "`--state-root`. `{target}` expands to the target name, which gives each target a state root and a lock of its own; `check` refuses it when two staged targets share a software root, and any other placeholder. Unset, eb-staged-rebuild takes EB_STAGED_REBUILD_STATE_ROOT, which a module can set where eb-pipeline cannot see it, else `.eb-staged-rebuild` next to the software tree."),
        #[serde(default = "d_lock_timeout")]
        lock_timeout: u64 => ("integer", "600", false,
            "`--lock-timeout`: seconds a staged line waits for the state root's lock, which another eb-staged-rebuild holds for the whole of its build and publish; 0 refuses at once. A line whose wait runs out is `refused`."),
        #[serde(default = "d_backend")]
        backend: String => ("string", "auto", false, "`auto`, `bwrap`, `userns` or `installpath`."),
        grace_hours: Option<u32> => ("integer", "tool default", false, "`--grace-hours`."),
        prepare: Option<String> => ("string", "none", false, "Executable passed as `--prepare`. Without it and with `[licences.gids]`, eb-pipeline is the preparation program (`exec staged-prepare`): a licensed line's staged tree and module file get its group and lose others' access before the swap."),
        ledger_config: Option<String> => ("string", "none", false,
            "JSON file passed as `--ledger-config`. A target can override this with `ledger_config`."),
    }
}

doc_struct! {
    /// Required licensed software.
    LicenceRequired {
        #[serde(default)]
        software: Vec<String> => ("array of string", "[]", false,
            "Package names that must each have a group, a threshold or an exemption."),
    }
}

doc_struct! {
    /// Licence enforcement mechanism; the data stays in the site file.
    Licences {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to skip the gate."),
        #[serde(default = "yes")]
        enforce: bool => ("boolean", "true", false,
            "Run the gate: every required name needs a group, a threshold or an exemption, and an empty configuration is refused."),
        #[serde(default)]
        groups: BTreeMap<String, String> => ("table of string", "{}", false,
            "Package name to unix group, exported as EB_PIPELINE_LICENCE_GROUP for lines of that package."),
        #[serde(default)]
        below_version: BTreeMap<String, String> => ("table of string", "{}", false,
            "Package name to version; the group applies below that version only."),
        required: Option<LicenceRequired> => ("table", "none", false,
            "Independent second list of licensed packages."),
        #[serde(default)]
        exempt: Vec<String> => ("array of string", "[]", false,
            "Required names that deliberately have no group."),
        #[serde(default)]
        evidence: BTreeMap<String, String> => ("table of string", "{}", false,
            "Package name to a string its own licence check compiles into its binaries, such as the revoked-keys path. `check --installed` calls a version at or above `below_version` exempt only when a file under its `bin/` holds it."),
        #[serde(default)]
        audit_roots: Vec<String> => ("array of string", "[]", false,
            "Absolute software trees `check --installed` reads when it names none; `*` in a component matches any name that does not start with `.`. Each tree's sibling `logs` directory is read too."),
        #[serde(default)]
        env: BTreeMap<String, BTreeMap<String, String>> => ("table of tables", "{}", false,
            "Environment per package name, `[licences.env.<Name>]`."),
        #[serde(default)]
        gids: BTreeMap<String, u32> => ("table of integer", "{}", false,
            "Unix group name to its numeric id, for every group of `groups`. With it and no `apply`, eb-pipeline applies the licence permissions itself after the build of every licensed line (`exec licence-apply`); no group database of the node is read."),
        apply: Option<String> => ("string", "none", false,
            "Command run after the build of every line whose package is in `groups` or `[licences.required]`, whatever the line's result, with EB_PIPELINE_LICENCE_GROUP (absent when the package has no group at that version), EB_PIPELINE_LINE_STATUS, EB_PIPELINE_LINE_EXIT, EB_PIPELINE_EASYCONFIG and EB_PIPELINE_LINE_OPTIONS. It applies the site's permissions to what the line installed. A non-zero status fails the line."),
    }
}

fn d_pin_timeout() -> u64 {
    120
}

doc_struct! {
    /// Where `run` keeps the easyblocks that `--include-easyblocks-from-commit` lines pin.
    EasyblocksPins {
        cache: String => ("string", "", true,
            "Absolute directory that holds one blobless bare repository per `url` and the files each pinned commit adds or changes, under `files/<commit>/`."),
        url: String => ("string", "", true,
            "The easybuild-easyblocks repository the commits are fetched from: `https://`, `ssh://` or `file://`."),
        git: String => ("string", "", true,
            "Absolute path of the git program; it runs without the host's system and global git configuration."),
        #[serde(default = "d_pin_timeout")]
        timeout_seconds: u64 => ("integer", "120", false,
            "The longest one git command may take."),
    }
}

doc_struct! {
    /// A source tarball built from the recipe repository's own tracked files.
    BuiltSource {
        tree: String => ("string", "", true,
            "Directory of `filesystems.configs_repo`, relative to it, whose files at `HEAD` the tarball holds."),
        tarball: String => ("string", "", true,
            "The committed tarball, relative to `filesystems.configs_repo`."),
        top: String => ("string", "", true,
            "Name of the one directory the tarball holds the files under."),
        mtime: u64 => ("integer", "", true,
            "Modification time of every member, in seconds since 1970."),
        recipes: String => ("string", "", true,
            "Directory, relative to `filesystems.configs_repo`, whose `.eb` files that name the tarball declare its SHA-256; one of them has to name it."),
        git: String => ("string", "", true,
            "Absolute path of the git program `git archive` runs from; it runs without the host's system and global git configuration."),
    }
}

doc_struct! {
    /// POST of each run's summary to a webhook.
    Notify {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to send nothing."),
        webhook: Option<String> => ("string", "none", false,
            "`http://` or `https://` URL each run POSTs its run directory's `summary.json` to, once it has written it. A secret: eb-pipeline prints only its scheme and host. Set this or `webhook_env`."),
        webhook_env: Option<String> => ("string", "none", false,
            "Environment variable that holds the URL, read when the run ends, which keeps the URL out of the site file. Set this or `webhook`."),
        #[serde(default = "d_notify_when")]
        when: String => ("string", "always", false,
            "`always`, or `problems` to POST only after a run whose exit code is not 0."),
        #[serde(default = "d_notify_timeout")]
        timeout_seconds: u64 => ("integer", "10", false,
            "Longest the POST may take. A POST that fails or times out is a warning; the run's exit code stays as it was."),
        #[serde(default = "d_curl")]
        curl: String => ("string", "curl", false,
            "curl that sends the POST; it reads the URL on its standard input, so the URL is in no process's arguments."),
    }
}

fn d_notify_when() -> String {
    "always".into()
}

fn d_notify_timeout() -> u64 {
    10
}

fn d_curl() -> String {
    "curl".into()
}

fn d_when() -> String {
    "clean".into()
}

doc_struct! {
    /// What `run` does with variables of its own environment before it
    /// starts anything.
    EnvironmentPolicy {
        #[serde(default)]
        refuse: Vec<String> => ("array of string", "[]", false,
            "Variables that stop `run` with 78 when they are set and not empty: each loads code into the programs a run starts, such as `LD_PRELOAD` or `PYTHONSTARTUP`, which the build account's environment does not set."),
        #[serde(default)]
        drop: Vec<String> => ("array of string", "[]", false,
            "Variables `run` removes from its own environment, and so from every command it starts, with a WARN for each that was set, such as `PYTHONPATH` or `EASYBUILD_HOOKS`."),
        #[serde(default)]
        keep: Vec<String> => ("array of string", "[]", false,
            "Variables `run` takes from the environment of the job, such as `HOME` or `USER`. With `keep` or `set` given, `run` removes every other variable of its own environment before it starts anything, so the commands it starts see what the site file names and nothing the job happened to inherit."),
        #[serde(default)]
        set: BTreeMap<String, String> => ("table", "{}", false,
            "Variables `run` sets in its own environment, by name and value, such as `MODULEPATH` or `PATH`: the environment a login shell would have given, written down. A name here is not also in `keep`, `refuse` or `drop`."),
    }
}

doc_struct! {
    /// What `--build-type NAME` changes over the whole site file, from
    /// `[build_types.NAME]`.
    SiteBuildType {
        #[serde(default)]
        install_root: Option<String> => ("string", "none", false,
            "Sets `filesystems.install_root`, and in every target the `site_prefix`, `software_root`, `modules_root` and `fetch_profile.software_prefix` it sets, to this path: one root for every install of the build type."),
        #[serde(default)]
        set: BTreeMap<String, toml::Value> => ("table", "{}", false,
            "Values set over the file by dotted key, after `install_root`: `\"caches.enabled\" = false`. A key reaches tables only, never into `targets`; `site.env_overrides` and `build_types` are not set here."),
        #[serde(default)]
        refuse_text: Vec<String> => ("array of string", "[]", false,
            "Text no value of the result may hold, such as the name of the production tree: a value left behind is a usage error that names its key."),
        #[serde(default)]
        refuse_options: Vec<String> => ("array of string", "[]", false,
            "Patterns, `fnmatch(3)`, of option names a list line may not carry in this build type, such as `--installp*`: matched against each `--word` of a line, before any `=`."),
        #[serde(default)]
        refuse_easyconfigs: Vec<String> => ("array of string", "[]", false,
            "Patterns, `fnmatch(3)`, of easyconfig file names this build type does not build, matched against the file name of each line."),
    }
}

impl Admission {
    /// Whether the table names where `stack admit` reads the quota.
    pub fn observes_quota(&self) -> bool {
        self.quota_gpfs.is_some() || self.quota_json.is_some()
    }
}

doc_struct! {
    /// The release binaries `install` puts in place and `install --verify`
    /// checks.
    Install {
        root: String => ("string", "", true,
            "Absolute directory each tool goes under, as `<root>/<name>/<version>/<name>`."),
        proxy: Option<String> => ("string", "none", false,
            "HTTP proxy URL each download goes through, such as `http://proxy:3128`; without it none is used, whatever the environment says."),
        asset_dir: Option<String> => ("string", "none", false,
            "Directory that holds the assets, each under the last part of its URL, read in place of downloading them: for a host without network access."),
        #[serde(default = "d_install_timeout")]
        timeout_seconds: u64 => ("integer", "600", false,
            "Longest one download may take."),
        #[serde(default)]
        tools: Vec<InstallTool> => ("array of table", "[]", false,
            "The pinned tools, `[[install.tools]]`."),
    }
}

doc_struct! {
    /// One pinned release binary.
    InstallTool {
        name: String => ("string", "", true,
            "The tool's name: its directory, and the file name of the program."),
        version: String => ("string", "", true,
            "Its version: a directory under the name, and text `<program> --version` must print."),
        url: String => ("string", "", true,
            "The `https://` URL of the release asset."),
        sha256: String => ("string", "", true,
            "SHA-256 of the asset, in lowercase hex, pinned here and never fetched beside it."),
        member: Option<String> => ("string", "none", false,
            "Path of the program inside a `.tar.xz` asset, read without extracting anything else; absent when the asset is the program."),
        program_sha256: Option<String> => ("string", "none", false,
            "SHA-256 of the program taken out of the archive; required with `member`, and only then."),
    }
}

fn d_install_timeout() -> u64 {
    600
}

fn d_anchor_wait() -> u64 {
    3600
}

fn d_easyconfigs_branch() -> String {
    "develop".into()
}

/// A `watch.abi_drift.probe` value: a program and its arguments. A string,
/// a shell command line before 0.11.0, is read only to be refused.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ProbeCommand {
    /// The program and its arguments, run with no shell.
    Argv(Vec<String>),
    /// A shell command line; refused.
    Text(String),
}

impl ProbeCommand {
    /// The program and its arguments; empty for a refused string.
    pub fn argv(&self) -> &[String] {
        match self {
            ProbeCommand::Argv(v) => v,
            ProbeCommand::Text(_) => &[],
        }
    }
}

doc_struct! {
    /// Host ABI fingerprint checks that trigger selective watch rebuilds.
    AbiDrift {
        #[serde(default)]
        enabled: bool => ("boolean", "false", false,
            "Set true to compare a host ABI fingerprint during `watch`; false leaves `watch` byte-identical to earlier behavior."),
        #[serde(default)]
        probe: BTreeMap<String, ProbeCommand> => ("table of array of string", "{}", false,
            "One command per fingerprint field, as a program and its arguments: `glibc = [\"ldd\", \"--version\"]`; `watch` runs each in the target environment, with no shell, and stores the field's trimmed standard output."),
        #[serde(default)]
        providers: BTreeMap<String, Vec<String>> => ("table of array of string", "{}", false,
            "One list of provider easyconfig file names per field; when a field changes, `watch` gives these names to `eb-stack rebuild-set --changed`."),
    }
}

doc_struct! {
    /// What each install was built against in EESSI, and the rebuild of the
    /// installs an EESSI change reaches.
    Watch {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to record nothing and refuse `watch`."),
        state_dir: Option<String> => ("string", "<install prefix>/.eb-pipeline-watch", false,
            "Directory of `<target>.json`, which holds what each recorded install of the target was built against; `{target}` is the target's name."),
        repository: Option<String> => ("string", "EESSI_CVMFS_REPO", false,
            "Directory whose CVMFS `user.revision` attribute is read; while it stays at the recorded revision, `watch` compares no modules."),
        #[serde(default)]
        modules_dirs: Vec<String> => ("array of string", "EESSI_MODULEPATH, EESSI_MODULEPATH_ACCEL", false,
            "EESSI module trees, in order, in place of the ones the module environment sets, as for a fixture tree."),
        #[serde(default)]
        easyconfigs: Vec<String> => ("array of string", "$EBROOTEASYBUILD/easybuild/easyconfigs", false,
            "Easyconfig trees `watch` gives `eb-stack stack shard` under EESSI's and the target's, where it finds the easyconfig of a vanished EESSI module, as EasyBuild's robot does."),
        #[serde(default = "yes")]
        rebuild_review: bool => ("boolean", "true", false,
            "Rebuild an install when a dependency `eb-stack rebuild-set` classes `review`, such as one only its build used, changed or vanished; false keeps it and warns."),
        abi_drift: Option<AbiDrift> => ("table", "none", false,
            "Opt-in host ABI drift checks for `watch`, with one probe command per field and one provider easyconfig list per field."),
    }
}

doc_struct! {
    /// Store a CycloneDX document from an eb-stack lock after a clean build.
    Sbom {
        #[serde(default = "yes")]
        enabled: bool => ("boolean", "true", false, "Set false to store nothing."),
        lock: Option<String> => ("string", "none", false,
            "Lock file given to `eb-stack stack sbom --lock`. After a clean build the CycloneDX document is `sbom.cdx.json` beside `summary.json`. Required when enabled."),
    }
}

doc_struct! {
    /// Resume a run only when the inputs still match the prior result.
    Resume {
        #[serde(default)]
        enabled: bool => ("boolean", "false", false,
            "Set true to record the input identity and each successful line's module files, and to allow `run --resume-result`. False or absent, a run records neither and `--resume-result` is refused."),
        #[serde(default)]
        easyconfigs: Vec<String> => ("array of string", "[]", false,
            "Easyconfig trees for `eb-stack stack order --easyconfigs` and, when `shards` is at least 2 and `[shards]` is not already planning, for `eb-stack stack shard --easyconfigs`. At least one is required when enabled, unless `[shards] easyconfigs` names one. `resume.easyconfigs` wins when it is not empty."),
        #[serde(default = "d_one")]
        shards: u32 => ("integer", "1", false,
            "When `[shards]` is not planning, the `--shards` of `eb-stack stack shard` that makes the prelude and shard restart boundaries. Below 2, the list stays one unit."),
    }
}

doc_struct! {
    /// Hash the exact inputs of a finalized plan into an RFC 9162 sidecar log.
    Attest {
        #[serde(default)]
        enabled: bool => ("boolean", "false", false,
            "Set true to append an input record on `plan` and on `run`. False or absent, neither command records one, and `verify` is refused."),
        log_dir: Option<String> => ("string", "none", false,
            "Directory of the sidecar log. Required when enabled, and kept for this log alone: `rfc9162-sidecar sync` records every file in it."),
        key: Option<String> => ("string", "none", false,
            "PKCS#8 PEM file passed to `rfc9162-sidecar snapshot --key`. Required when enabled."),
        origin: Option<String> => ("string", "none", false,
            "Checkpoint origin passed to `rfc9162-sidecar snapshot --origin`. Required when enabled. A trusted line names this origin."),
        #[serde(default)]
        trusted: Vec<String> => ("array of string", "[]", false,
            "Verifier lines `name+keyid+base64` passed to `rfc9162-sidecar verify-proof --trusted`. At least one is required when enabled."),
        #[serde(default = "d_sidecar")]
        bin: String => ("string", "rfc9162-sidecar", false,
            "The `rfc9162-sidecar` program. It is not probed with `--version`."),
        image_digest_env: Option<String> => ("string", "none", false,
            "Environment variable that holds the container image digest. When set, an empty value refuses the attestation."),
        #[serde(default)]
        easyconfigs: Vec<String> => ("array of string", "[]", false,
            "Easyconfig trees for `eb-stack stack order --easyconfigs`. When empty, `resume.easyconfigs` is used, then `shards.easyconfigs`."),
        #[serde(default)]
        easyblocks: Vec<String> => ("array of string", "[]", false,
            "Directories searched for the Python file that defines each resolved easyblock class. A class with no file is recorded with an empty path."),
        #[serde(default)]
        patches: Vec<String> => ("array of string", "[]", false,
            "Extra directories searched, with the easyconfig's directory and the easyconfig trees, for a patch a resolved easyconfig names."),
    }
}

doc_struct! {
    /// Publish and verify signed relocatable software closures via `eb-local` and `eb-stack ledger`.
    Closure {
        #[serde(default)]
        enabled: bool => ("boolean", "false", false,
            "Set true to enable `eb-pipeline closure publish`."),
        #[serde(default = "d_closure_format")]
        format: String => ("string", "tar.zst", false,
            "Default archive format passed to `eb-local closure export`: `tar.zst`, `tar.gz`, or `tar`."),
        sign_key: Option<String> => ("string", "none", false,
            "Absolute path to an OpenSSH Ed25519 private key passed to `eb-local closure export --sign`."),
        allowed_signers: Option<String> => ("string", "none", false,
            "Absolute path to an OpenSSH allowed_signers file passed to `eb-local closure verify --allowed-signers`."),
        ledger_log: Option<String> => ("string", "none", false,
            "Absolute path to the per-stack `eb-stack` JSON Lines ledger where `closure publish` records each closure."),
        ledger_key: Option<String> => ("string", "none", false,
            "Absolute path to the Ed25519 PKCS#8 PEM key passed to `eb-stack ledger append --key`."),
        ledger_head: Option<String> => ("string", "none", false,
            "Absolute path to the signed head JSON file updated by `eb-stack ledger append --head-out` and read by `eb-stack ledger prove --head`."),
        ledger_pubkey: Option<String> => ("string", "none", false,
            "Absolute path to the Ed25519 public key (PEM or 64 hex) passed to `eb-stack ledger prove --public-key` and `eb-local closure verify --ledger-pubkey`."),
        stack: Option<String> => ("string", "none", false,
            "Stack label recorded in the `eb-stack` ledger entry; defaults to `site.stack_generation` or `site.name`."),
        actor: Option<String> => ("string", "none", false,
            "Actor label recorded in the `eb-stack` ledger entry; defaults to `site.name`."),
    }
}

doc_struct! {
    /// Emit a signed per-shard module inventory after a clean build for `eb-stack where`.
    Inventory {
        #[serde(default)]
        enabled: bool => ("boolean", "false", false,
            "Set true to run `eb-where emit` after a clean build so login nodes can answer `eb-stack where`."),
        out_dir: Option<String> => ("string", "none", false,
            "Shared world-readable `noarch` directory where `<out_dir>/shards/<target>/<shard>.json` is written. Required when enabled."),
        modules_dir: Option<String> => ("string", "none", false,
            "Lmod `modules/all` directory to scan; defaults to `<filesystems.install_root>/modules/all`."),
        key: Option<String> => ("string", "none", false,
            "Optional Ed25519 private signing key (PKCS#8 PEM or 64-hex seed). Must not reside inside `out_dir`."),
        scope: Option<String> => ("string", "none", false,
            "Optional scope override (`arch` or `noarch`; defaults to `noarch` when target is `noarch` else `arch`)."),
        shard: Option<String> => ("string", "none", false,
            "Shard identifier written under `<out_dir>/shards/<target>/<shard>.json`; defaults to the run's build id or `full`."),
    }
}

doc_struct! {
    /// A site file.
    Site {
        schema_version: u32 => ("integer", "", true, "Schema version; 1."),
        kind: String => ("string", "", true, "File kind; `site`."),
        site: SiteInfo => ("table", "", true, "Site identity and tools."),
        scheduler: Scheduler => ("table", "", true, "Scheduler launch settings."),
        phase_defaults: Option<PhaseArgs> => ("table", "none", false, "Launch arguments per phase role."),
        targets: Vec<Target> => ("array of table", "", true, "Node types; at least one."),
        filesystems: Filesystems => ("table", "", true, "Paths."),
        list: Option<ListPolicy> => ("table", "none", false,
            "What a build list line may carry; absent, a line is passed to `eb` as written."),
        admission: Option<Admission> => ("table", "none", false, "Inode admission."),
        shards: Option<Shards> => ("table", "none", false, "Shard planning."),
        resume: Option<Resume> => ("table", "none", false,
            "When enabled, `run` records the `eb-stack stack order --hashes-out` identity and can resume from it with `--resume-result`. Absent, a run does not record an identity."),
        attest: Option<Attest> => ("table", "none", false,
            "When enabled, `plan` and `run` append a hash of the exact inputs to an RFC 9162 sidecar log. Absent, they record nothing."),
        sources: Option<Sources> => ("table", "none", false, "Source prefetch."),
        #[serde(default)]
        modules: Modules => ("table", "{}", false,
            "Environment modules; absent, no module is loaded and no wrapper starts."),
        caches: Option<Caches> => ("table", "none", false, "Module caches."),
        checks: Option<Checks> => ("table", "none", false,
            "A test command run after a clean build and before caches."),
        logs: Option<Logs> => ("table", "none", false, "Log handling."),
        rebuild: Option<Rebuild> => ("table", "none", false, "Staged rebuild."),
        licences: Option<Licences> => ("table", "none", false, "Licence enforcement."),
        easyblocks_pins: Option<EasyblocksPins> => ("table", "none", false,
            "Where `run` materializes `--include-easyblocks-from-commit` pins; without it such a line goes to EasyBuild as it stands."),
        environment: Option<EnvironmentPolicy> => ("table", "none", false,
            "Variables of eb-pipeline's own environment that `run` refuses or drops before it starts anything; none without the table."),
        notify: Option<Notify> => ("table", "none", false, "Webhook POST of each run's summary; none without the table."),
        sbom: Option<Sbom> => ("table", "none", false,
            "After a clean build, `eb-stack stack sbom --lock` writes `sbom.cdx.json` beside `summary.json`."),
        watch: Option<Watch> => ("table", "none", false, "Records what each install was built against in EESSI, for `watch`; none without the table."),
        closure: Option<Closure> => ("table", "none", false, "Signed relocatable closure publication and verification, for `closure publish` and `closure verify`; none without the table."),
        #[serde(default)]
        build_wrappers: BTreeMap<String, Vec<String>> => ("table of arrays", "{}", false,
            "A command that runs one line's build in place of `eb`, by easyconfig file name: `\"X.eb\" = [\"bash\", \"wrap.sh\"]` builds X.eb as `bash wrap.sh eb X.eb ...`. Only the build: source fetches and probes run `eb` itself. Refused for a staged rebuild, which runs `eb` through eb-staged-rebuild."),
        #[serde(default)]
        install: Option<Install> => ("table", "none", false,
            "The release binaries `install` puts in place, each pinned by its SHA-256; none without the table."),
        #[serde(default)]
        built_sources: Vec<BuiltSource> => ("array of table", "[]", false,
            "Source tarballs the recipe repository builds from its own tracked files, which `check --built-sources` rebuilds from `HEAD` and compares."),
        #[serde(default)]
        build_types: BTreeMap<String, SiteBuildType> => ("table of tables", "{}", false,
            "Values a build type changes over the whole file, `[build_types.NAME]`, applied when a command reads the file with `--build-type NAME`."),
        inventory: Option<Inventory> => ("table", "none", false, "Signed per-shard module inventory emission after a clean build, for `eb-stack where`; none without the table."),
    }
}

/// Every documented table, by its path in the file.
pub const SECTIONS: &[(&str, &[FieldDoc])] = &[
    ("", Site::FIELDS),
    ("site", SiteInfo::FIELDS),
    ("site.tools", Tools::FIELDS),
    ("site.tools.<tool>", ToolSpec::FIELDS),
    ("scheduler", Scheduler::FIELDS),
    ("phase_defaults", PhaseArgs::FIELDS),
    ("targets[]", Target::FIELDS),
    ("targets[].phases", PhaseArgs::FIELDS),
    ("targets[].route", Route::FIELDS),
    ("targets[].select", Select::FIELDS),
    ("targets[].hardware", Hardware::FIELDS),
    ("targets[].cpu_hardware", Hardware::FIELDS),
    ("targets[].build_types.<name>", BuildTypeOverride::FIELDS),
    ("filesystems", Filesystems::FIELDS),
    ("list", ListPolicy::FIELDS),
    ("admission", Admission::FIELDS),
    ("shards", Shards::FIELDS),
    ("resume", Resume::FIELDS),
    ("attest", Attest::FIELDS),
    ("sources", Sources::FIELDS),
    ("sources.assets[]", OfflineAsset::FIELDS),
    ("sources.foreign[]", ForeignInput::FIELDS),
    ("modules", Modules::FIELDS),
    ("modules.eessi", Eessi::FIELDS),
    ("modules.env[]", ModuleEnv::FIELDS),
    ("caches", Caches::FIELDS),
    ("caches.targets[]", CacheTarget::FIELDS),
    ("checks", Checks::FIELDS),
    ("logs", Logs::FIELDS),
    ("logs.rotate", Rotate::FIELDS),
    ("rebuild", Rebuild::FIELDS),
    ("licences", Licences::FIELDS),
    ("easyblocks_pins", EasyblocksPins::FIELDS),
    ("licences.required", LicenceRequired::FIELDS),
    ("environment", EnvironmentPolicy::FIELDS),
    ("notify", Notify::FIELDS),
    ("sbom", Sbom::FIELDS),
    ("watch", Watch::FIELDS),
    ("watch.abi_drift", AbiDrift::FIELDS),
    ("closure", Closure::FIELDS),
    ("install", Install::FIELDS),
    ("install.tools[]", InstallTool::FIELDS),
    ("build_types.<name>", SiteBuildType::FIELDS),
    ("built_sources[]", BuiltSource::FIELDS),
    ("inventory", Inventory::FIELDS),
];

/// Render the key reference as plain text.
pub fn reference() -> String {
    let mut out = String::new();
    out.push_str("Site file reference (kind = \"site\", schema_version = 1)\n");
    out.push_str("Unknown keys are errors. Absent optional sections are skipped.\n");
    for (path, fields) in SECTIONS {
        out.push('\n');
        out.push_str(&format!(
            "[{}]\n",
            if path.is_empty() { "top level" } else { path }
        ));
        for f in *fields {
            out.push_str(&format!(
                "  {} ({}, {}{})\n      {}\n",
                f.key,
                f.ty,
                if f.required { "required" } else { "optional" },
                if f.default.is_empty() {
                    String::new()
                } else {
                    format!(", default: {}", f.default)
                },
                f.doc
            ));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Keys a struct accepts, read from serde's unknown-field error.
    fn accepted<T: serde::de::DeserializeOwned>() -> Vec<String> {
        let err = match toml::from_str::<T>("zz_probe = 1") {
            Ok(_) => panic!("probe key accepted"),
            Err(e) => e.to_string(),
        };
        let line = err
            .lines()
            .find(|l| l.contains("expected one of") || l.contains("expected `"))
            .unwrap_or_else(|| panic!("no key list in: {err}"));
        let rest = line.split("expected").nth(1).unwrap();
        let mut keys: Vec<String> = rest
            .split('`')
            .skip(1)
            .step_by(2)
            .map(str::to_string)
            .collect();
        keys.sort();
        keys
    }

    fn documented(f: &[FieldDoc]) -> Vec<String> {
        let mut k: Vec<String> = f.iter().map(|d| d.key.to_string()).collect();
        k.sort();
        k
    }

    macro_rules! check_all {
        ($($t:ident),* $(,)?) => {{
            let mut seen: Vec<Vec<String>> = Vec::new();
            $(
                assert_eq!(
                    accepted::<$t>(),
                    documented($t::FIELDS),
                    "{} fields and documentation differ",
                    stringify!($t)
                );
                seen.push(documented($t::FIELDS));
            )*
            seen
        }};
    }

    #[test]
    fn every_field_is_documented() {
        let seen = check_all!(
            Site,
            SiteInfo,
            Tools,
            ToolSpec,
            Scheduler,
            PhaseArgs,
            Target,
            Route,
            Select,
            Hardware,
            BuildTypeOverride,
            Filesystems,
            ListPolicy,
            Admission,
            Shards,
            Resume,
            Attest,
            Sources,
            OfflineAsset,
            ForeignInput,
            Modules,
            Eessi,
            Caches,
            CacheTarget,
            Checks,
            Logs,
            Rotate,
            Rebuild,
            Licences,
            EasyblocksPins,
            LicenceRequired,
            EnvironmentPolicy,
            SiteBuildType,
            Install,
            InstallTool,
            Notify,
            Sbom,
            AbiDrift,
            Watch,
            Closure,
            BuiltSource,
            ModuleEnv,
            Inventory,
        );
        // Every documented table appears in the printed reference.
        for (_, fields) in SECTIONS {
            assert!(seen.contains(&documented(fields)));
        }
        let text = reference();
        for (_, fields) in SECTIONS {
            for f in *fields {
                assert!(!f.doc.is_empty() && !f.ty.is_empty(), "{}", f.key);
                assert!(text.contains(f.doc), "{} missing from reference", f.key);
            }
        }
    }

    #[test]
    fn required_keys_match_the_contract() {
        let req: Vec<&str> = Site::FIELDS
            .iter()
            .filter(|f| f.required)
            .map(|f| f.key)
            .collect();
        for k in ["site", "scheduler", "targets", "filesystems"] {
            assert!(req.contains(&k), "{k} must be required");
        }
        for k in [
            "modules",
            "list",
            "admission",
            "shards",
            "sources",
            "caches",
            "checks",
            "logs",
            "rebuild",
            "licences",
            "phase_defaults",
            "notify",
            "sbom",
            "watch",
        ] {
            assert!(!req.contains(&k), "{k} must be optional");
        }
    }

    #[test]
    fn cache_targets_use_the_documented_empty_default() {
        let caches: Caches = toml::from_str("").unwrap();
        assert!(caches.enabled);
        assert!(caches.targets.is_empty());
    }

    #[test]
    fn site_without_modules_table_loads_nothing() {
        let text = "schema_version = 1\nkind = \"site\"\n[site]\nname = \"w\"\n\
                    [scheduler]\nkind = \"local\"\n[[targets]]\nname = \"cpu\"\n\
                    build_lists = [\"software.list\"]\ndefault = true\n[filesystems]\n\
                    scratch = \"/srv/s\"\ntmp = \"/srv/s/tmp\"\nbuild_path = \"/srv/s/b\"\n\
                    install_root = \"/srv/sw\"\nlog_root = \"/srv/logs\"\n";
        let s: Site = toml::from_str(text).expect("a site without [modules] parses");
        assert_eq!(s.modules, Modules::default());
        assert!(s.modules.init.is_empty());
        assert!(s.modules.lmod_cmd.is_none());
        let m: Modules =
            toml::from_str("lmod_cmd = \"/usr/bin/lmod\"").expect("[modules] without init parses");
        assert!(m.init.is_empty());
    }
}

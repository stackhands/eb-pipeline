//! Site file schema structs and field documentation table.
//!
//! Matches `src/schema.rs` field-for-field so `eb-pipeline schema` and site
//! parsing share one single source of truth.
const std = @import("std");
const zc = @import("zig_common");

const Allocator = std.mem.Allocator;

/// One documented key of the site file.
pub const FieldDoc = struct {
    key: []const u8,
    ty: []const u8,
    default: []const u8,
    required: bool,
    doc: []const u8,
};

/// Ordered key-value string map (keys sorted lexicographically on decode/emit).
pub const StringMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: []const u8,
    };

    pub fn get(self: StringMap, key: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn containsKey(self: StringMap, key: []const u8) bool {
        return self.get(key) != null;
    }

    pub fn isEmpty(self: StringMap) bool {
        return self.entries.len == 0;
    }
};

/// Ordered map from string key to nested `StringMap`.
pub const NestedStringMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: StringMap,
    };

    pub fn get(self: NestedStringMap, key: []const u8) ?StringMap {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn isEmpty(self: NestedStringMap) bool {
        return self.entries.len == 0;
    }
};

/// Ordered map from string key to `[]const []const u8`.
pub const StringListMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: []const []const u8,
    };

    pub fn get(self: StringListMap, key: []const u8) ?[]const []const u8 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn isEmpty(self: StringListMap) bool {
        return self.entries.len == 0;
    }
};

/// Ordered map from string key to a `u32` (`licences.gids`).
pub const U32Map = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: u32,
    };

    pub fn get(self: U32Map, key: []const u8) ?u32 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn containsKey(self: U32Map, key: []const u8) bool {
        return self.get(key) != null;
    }

    pub fn isEmpty(self: U32Map) bool {
        return self.entries.len == 0;
    }
};

/// A TOML value kept for `[build_types.*.set]`, which may set any site value.
pub const TomlVal = union(enum) {
    string: []const u8,
    integer: i64,
    whole: u64,
    float: f64,
    boolean: bool,
    array: []const TomlVal,
    table: []const TomlPair,
    datetime: []const u8,
};

pub const TomlPair = struct {
    key: []const u8,
    value: TomlVal,
};

/// A `watch.abi_drift.probe` value: a program and its arguments. A string,
/// a shell command line before 0.11.0, is read only to be refused.
pub const ProbeCommand = union(enum) {
    /// The program and its arguments, run with no shell.
    argv: []const []const u8,
    /// A shell command line; refused.
    text: []const u8,

    /// The program and its arguments; empty for a refused string.
    pub fn argvOf(self: ProbeCommand) []const []const u8 {
        return switch (self) {
            .argv => |v| v,
            .text => &.{},
        };
    }
};

/// Ordered map from fingerprint field to `ProbeCommand`.
pub const ProbeMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: ProbeCommand,
    };

    pub fn get(self: ProbeMap, key: []const u8) ?ProbeCommand {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn containsKey(self: ProbeMap, key: []const u8) bool {
        return self.get(key) != null;
    }

    pub fn isEmpty(self: ProbeMap) bool {
        return self.entries.len == 0;
    }
};

/// Ordered map from build-type name to `BuildTypeOverride`.
pub const BuildTypeMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: BuildTypeOverride,
    };

    pub fn get(self: BuildTypeMap, key: []const u8) ?*const BuildTypeOverride {
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.key, key)) return &e.value;
        }
        return null;
    }
};

/// `site.env_overrides`: which `EB_PIPELINE__*` variables may set a value over the site file.
pub const EnvOverrides = union(enum) {
    mode: []const u8,
    keys: []const []const u8,

    pub const default_val: EnvOverrides = .{ .mode = "all" };
};

/// How `cpu-prerequisites` and `prelude` lines share scheduler allocations.
pub const PreludeBatching = enum {
    waves,
    unit,
    line,

    pub fn parse(s: []const u8) ?PreludeBatching {
        if (std.mem.eql(u8, s, "waves")) return .waves;
        if (std.mem.eql(u8, s, "unit")) return .unit;
        if (std.mem.eql(u8, s, "line")) return .line;
        return null;
    }

    pub fn asStr(self: PreludeBatching) []const u8 {
        return @tagName(self);
    }
};

pub const ToolSpec = struct {
    bin: ?[]const u8 = null,
    min_version: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "bin", .ty = "string", .default = "the tool's own name, looked up on PATH", .required = false, .doc = "Executable path or name." },
        .{ .key = "min_version", .ty = "string", .default = "none", .required = false, .doc = "Minimum version as dotted numbers. The tool's `--version` output is probed and a lower version stops the run with exit 2 before any work." },
    };
};

pub const Tools = struct {
    eb_stack: ?ToolSpec = null,
    eb_keep_logs: ?ToolSpec = null,
    eb_staged_rebuild: ?ToolSpec = null,
    eb_local: ?ToolSpec = null,
    eb_where: ?ToolSpec = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "eb_stack", .ty = "table", .default = "bin eb-stack", .required = false, .doc = "eb-stack, called for `stack shard`, `stack admit`, `stack sbom` and offline-bundle planning. With `[resume]` enabled, `run` also calls `stack order --hashes-out` and may call `stack shard` for restart boundaries. With `[attest]` enabled, `plan` and `run` call `stack order` and may call `recipe easyblock`." },
        .{ .key = "eb_keep_logs", .ty = "table", .default = "bin eb-keep-logs", .required = false, .doc = "eb-keep-logs, called for `failed` and `rotate`." },
        .{ .key = "eb_staged_rebuild", .ty = "table", .default = "bin eb-staged-rebuild", .required = false, .doc = "eb-staged-rebuild, called for lines that rebuild a live install." },
        .{ .key = "eb_local", .ty = "table", .default = "bin eb-local", .required = false, .doc = "eb-local, called by `closure publish` and `closure verify`." },
        .{ .key = "eb_where", .ty = "table", .default = "bin eb-where", .required = false, .doc = "eb-where, called when `[inventory]` is enabled to emit signed per-shard module inventories for `eb-stack where`." },
    };
};

pub const SiteInfo = struct {
    name: []const u8,
    project: ?[]const u8 = null,
    build_account: ?[]const u8 = null,
    default_group: ?[]const u8 = null,
    stack_generation: ?[]const u8 = null,
    env_overrides: EnvOverrides = EnvOverrides.default_val,
    tools: ?Tools = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "name", .ty = "string", .default = "", .required = true, .doc = "Site label used in receipts and job names." },
        .{ .key = "project", .ty = "string", .default = "site.name", .required = false, .doc = "Value of the `{project}` placeholder in `scheduler.job_name_template`." },
        .{ .key = "build_account", .ty = "string", .default = "none", .required = false, .doc = "Account that owns installs; informational, exported as EB_PIPELINE_BUILD_ACCOUNT." },
        .{ .key = "default_group", .ty = "string", .default = "none", .required = false, .doc = "Default unix group of installs; exported as EB_PIPELINE_DEFAULT_GROUP." },
        .{ .key = "stack_generation", .ty = "string", .default = "none", .required = false, .doc = "Label of the software generation; not interpreted." },
        .{ .key = "env_overrides", .ty = "string or array of string", .default = "all", .required = false, .doc = "Which `EB_PIPELINE__SECTION__KEY` variables may set a value over this file: `all`, `none`, or an array of the keys that may be set, each a dotted path such as `filesystems.scratch`. It is read from the file, and no variable sets it. A variable that it does not allow is not ignored: every command that reads the site file exits 2 and names it." },
        .{ .key = "tools", .ty = "table", .default = "all tools looked up on PATH, no minimum version", .required = false, .doc = "Tool binaries and minimum versions, `[site.tools.<tool>]`." },
    };
};

pub const Scheduler = struct {
    kind: []const u8,
    launch: []const u8 = "",
    common_args: []const []const u8 = &.{},
    env: StringMap = .{},
    job_name_template: []const u8 = "{project}-{build}-{phase}",
    sbatch: ?[]const u8 = null,
    squeue: ?[]const u8 = null,
    scancel: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "kind", .ty = "string", .default = "", .required = true, .doc = "`slurm` (phases launch through `launch`) or `local` (phases run directly, phase arguments ignored)." },
        .{ .key = "launch", .ty = "string", .default = "none", .required = false, .doc = "Launch command for `slurm`, its program by absolute path; required with `slurm`. No program is looked up on PATH." },
        .{ .key = "common_args", .ty = "array of string", .default = "[]", .required = false, .doc = "Arguments added to every launch line, before the per-phase arguments." },
        .{ .key = "env", .ty = "table of string", .default = "{}", .required = false, .doc = "Environment exported to every phase." },
        .{ .key = "job_name_template", .ty = "string", .default = "{project}-{build}-{phase}", .required = false, .doc = "Job name. Placeholders: {project}, {build}, {phase}, {target}." },
        .{ .key = "sbatch", .ty = "string", .default = "none", .required = false, .doc = "Absolute path of Slurm's sbatch, which submits the admission anchor; required with `admission.anchor`." },
        .{ .key = "squeue", .ty = "string", .default = "none", .required = false, .doc = "Absolute path of Slurm's squeue, which tells whether the anchor runs and, with `admission.live_jobs_user`, which jobs run; required with either." },
        .{ .key = "scancel", .ty = "string", .default = "none", .required = false, .doc = "Absolute path of Slurm's scancel, which cancels the anchor when the run ends; required with `admission.anchor`." },
    };
};

pub const PhaseArgs = struct {
    plan: ?[]const u8 = null,
    build: ?[]const u8 = null,
    short: ?[]const u8 = null,
    cpu: ?[]const u8 = null,
    cache: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "plan", .ty = "string", .default = "none", .required = false, .doc = "Launch arguments of the planning phase (`stack shard`), split on whitespace with quotes honoured." },
        .{ .key = "build", .ty = "string", .default = "none", .required = false, .doc = "Launch arguments of build phases." },
        .{ .key = "short", .ty = "string", .default = "none", .required = false, .doc = "Launch arguments of short phases: admission, source prefetch, log handling." },
        .{ .key = "cpu", .ty = "string", .default = "none", .required = false, .doc = "Launch arguments of CPU-only prerequisite builds; the target's `route` wraps these. Without them, the build role's." },
        .{ .key = "cache", .ty = "string", .default = "none", .required = false, .doc = "Launch arguments of the module cache phase when a cache entry sets none." },
    };
};

pub const default_route_phases = [_][]const u8{"build"};

pub const Route = struct {
    kind: []const u8 = "none",
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    env: StringMap = .{},
    runtime_root: ?[]const u8 = null,
    shares_ro: []const []const u8 = &.{},
    shares_rw: []const []const u8 = &.{},
    receipt_digest_env: ?[]const u8 = null,
    phases: []const []const u8 = &default_route_phases,

    pub const fields = [_]FieldDoc{
        .{ .key = "kind", .ty = "string", .default = "none", .required = false, .doc = "`none` or `command`." },
        .{ .key = "command", .ty = "string", .default = "none", .required = false, .doc = "Wrapper command placed before the launch line of CPU-role phases; required for kind `command`." },
        .{ .key = "args", .ty = "array of string", .default = "[]", .required = false, .doc = "Argument templates placed after `command`. When present, a `--` follows them and the phase command comes after it. Placeholders: {phase_dir}, {log_dir}, {work_dir}, {target}, {phase}, {runtime_root}, {shares_ro}, {shares_rw}. {phase_dir} is `<log_dir>/<phase>` and is created before the command starts; {work_dir} is the target's `filesystems.build_path`; the share placeholders join the rendered lists with `:`." },
        .{ .key = "env", .ty = "table of string", .default = "{}", .required = false, .doc = "Environment exported to the routed command; values accept the same placeholders as `args`." },
        .{ .key = "runtime_root", .ty = "string", .default = "none", .required = false, .doc = "Root of the route's runtime; exported as EB_PIPELINE_ROUTE_RUNTIME_ROOT and available as {runtime_root}." },
        .{ .key = "shares_ro", .ty = "array of string", .default = "[]", .required = false, .doc = "Paths shared read-only into the route; placeholders {phase_dir}, {log_dir}, {work_dir}, {target}, {phase} allowed, as in `args`. Exported joined with `:` as EB_PIPELINE_ROUTE_SHARES_RO." },
        .{ .key = "shares_rw", .ty = "array of string", .default = "[]", .required = false, .doc = "Paths shared read-write into the route; same placeholders as `shares_ro`. Exported as EB_PIPELINE_ROUTE_SHARES_RW." },
        .{ .key = "receipt_digest_env", .ty = "string", .default = "none", .required = false, .doc = "Name of an environment variable that holds a receipt digest. `run` refuses with exit 78 when it is unset or empty and passes the value to the routed command as EB_PIPELINE_ROUTE_RECEIPT_DIGEST; `plan` shows `${NAME}`." },
        .{ .key = "phases", .ty = "array of string", .default = "[\"build\"]", .required = false, .doc = "Phases whose CPU-role commands go through the route: `build`, `sources`." },
    };
};

pub const Select = struct {
    option: []const u8,
    value: []const u8,
    aliases: []const []const u8 = &.{},
    exclude_option: ?[]const u8 = null,
    separator: []const u8 = ",",
    when_absent: []const u8 = "all",
    strip: bool = false,

    pub const fields = [_]FieldDoc{
        .{ .key = "option", .ty = "string", .default = "", .required = true, .doc = "Long option that carries the selection on a build list line, leading dashes included: `option = \"--name\"` reads `--name=a,b` or `--name a,b`." },
        .{ .key = "value", .ty = "string", .default = "", .required = true, .doc = "This target's token in the option's value list." },
        .{ .key = "aliases", .ty = "array of string", .default = "[]", .required = false, .doc = "Further tokens that name this target, such as the name of a group it belongs to. A line that lists any of them, or `value`, is planned for the target." },
        .{ .key = "exclude_option", .ty = "string", .default = "none", .required = false, .doc = "Long option that leaves a line out, leading dashes included: a line that lists `value` or an alias under it is not planned for this target, whatever `option` says. Read with the same `separator` and removed with `strip`." },
        .{ .key = "separator", .ty = "string", .default = ",", .required = false, .doc = "Separator between tokens in the option's value." },
        .{ .key = "when_absent", .ty = "string", .default = "all", .required = false, .doc = "`all` plans a line that lacks the option for this target; `none` skips it." },
        .{ .key = "strip", .ty = "boolean", .default = "false", .required = false, .doc = "Remove the option from the line before `eb` is called." },
    };
};

pub const Hardware = struct {
    vendor_id: ?[]const u8 = null,
    cpu_family: ?u32 = null,
    model: ?u32 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "vendor_id", .ty = "string", .default = "none", .required = false, .doc = "CPU vendor id." },
        .{ .key = "cpu_family", .ty = "integer", .default = "none", .required = false, .doc = "CPU family." },
        .{ .key = "model", .ty = "integer", .default = "none", .required = false, .doc = "CPU model." },
    };
};

pub const BuildTypeOverride = struct {
    eb_optarch: ?[]const u8 = null,
    max_parallel: ?u32 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "eb_optarch", .ty = "string", .default = "target value", .required = false, .doc = "EASYBUILD_OPTARCH for this build type." },
        .{ .key = "max_parallel", .ty = "integer", .default = "target value", .required = false, .doc = "EASYBUILD_MAX_PARALLEL for this build type." },
    };
};

pub const Target = struct {
    name: []const u8,
    build_lists: []const []const u8 = &.{},
    eb_optarch: ?[]const u8 = null,
    max_parallel: ?u32 = null,
    cuda_compute_capabilities: ?[]const u8 = null,
    cpu_target: ?[]const u8 = null,
    accel_target: ?[]const u8 = null,
    site_prefix: ?[]const u8 = null,
    software_root: ?[]const u8 = null,
    modules_root: ?[]const u8 = null,
    staged: ?bool = null,
    ledger_config: ?[]const u8 = null,
    default: bool = false,
    phases: ?PhaseArgs = null,
    route: ?Route = null,
    select: ?Select = null,
    hardware: ?Hardware = null,
    cpu_hardware: ?Hardware = null,
    /// Pre-serialized compact sorted-key JSON of `[targets.fetch_profile]`, when present.
    fetch_profile_json: ?[]const u8 = null,
    package_env: NestedStringMap = .{},
    build_types: BuildTypeMap = .{},

    pub const fields = [_]FieldDoc{
        .{ .key = "name", .ty = "string", .default = "", .required = true, .doc = "Target name; unique across the file." },
        .{ .key = "build_lists", .ty = "array of string", .default = "[]", .required = false, .doc = "Names of build list files that belong to this target; checked against `--lists-dir`." },
        .{ .key = "eb_optarch", .ty = "string", .default = "none", .required = false, .doc = "EASYBUILD_OPTARCH." },
        .{ .key = "max_parallel", .ty = "integer", .default = "none", .required = false, .doc = "EASYBUILD_MAX_PARALLEL." },
        .{ .key = "cuda_compute_capabilities", .ty = "string", .default = "none", .required = false, .doc = "EASYBUILD_CUDA_COMPUTE_CAPABILITIES." },
        .{ .key = "cpu_target", .ty = "string", .default = "none", .required = false, .doc = "CPU software subdirectory in EESSI form (`x86_64/amd/zen4`, `aarch64/neoverse_v1`), exported through `modules.eessi.cpu_override_var`." },
        .{ .key = "accel_target", .ty = "string", .default = "none", .required = false, .doc = "Accelerator subdirectory in EESSI form (`accel/nvidia/cc90`, `accel/amd/gfx90a`), exported through `modules.eessi.accel_override_var`; empty means none." },
        .{ .key = "site_prefix", .ty = "string", .default = "none", .required = false, .doc = "Install prefix of the target; EASYBUILD_INSTALLPATH and EESSI_SITE_SOFTWARE_PREFIX. Falls back to `filesystems.install_root`. With `modules.eessi.site_install`, EESSI-extend replaces EASYBUILD_INSTALLPATH when it loads; `explain` shows its path as `install_note`." },
        .{ .key = "software_root", .ty = "string", .default = "<install prefix>/software", .required = false, .doc = "Live software root of the target; passed to eb-staged-rebuild `--software`. With `modules.eessi.site_install` a staged rebuild takes the software tree EasyBuild installs into on the build node instead, under the path EESSI-extend sets." },
        .{ .key = "modules_root", .ty = "string", .default = "<install prefix>/modules", .required = false, .doc = "Live modules root of the target; passed to eb-staged-rebuild `--modules` and searched for installed modules at `<modules_root>/all/<Name>/<version>[.lua]`. With `modules.eessi.site_install` a staged rebuild takes the module tree EasyBuild installs into on the build node instead, under the path EESSI-extend sets." },
        .{ .key = "staged", .ty = "boolean", .default = "rebuild.staged", .required = false, .doc = "Overrides `rebuild.staged` for this target." },
        .{ .key = "ledger_config", .ty = "string", .default = "rebuild.ledger_config", .required = false, .doc = "Overrides `rebuild.ledger_config` for this target. A ledger configuration names one `target`, so two targets that take staged rebuilds cannot share one." },
        .{ .key = "default", .ty = "boolean", .default = "false", .required = false, .doc = "Marks the default target of the site; informational." },
        .{ .key = "phases", .ty = "table", .default = "phase_defaults", .required = false, .doc = "Overrides of `[phase_defaults]` for this target." },
        .{ .key = "route", .ty = "table", .default = "none", .required = false, .doc = "CPU phase wrapper." },
        .{ .key = "select", .ty = "table", .default = "none", .required = false, .doc = "Per-line target selection; without it every line is planned for every target." },
        .{ .key = "hardware", .ty = "table", .default = "none", .required = false, .doc = "Hardware identity of the target's build nodes; exported only when `cpu_hardware` is set." },
        .{ .key = "cpu_hardware", .ty = "table", .default = "none", .required = false, .doc = "Hardware identity of the nodes that build CPU-role units. When set, the source prefetch and build commands of each line export a class as EB_PIPELINE_HW_VENDOR_ID, EB_PIPELINE_HW_CPU_FAMILY and EB_PIPELINE_HW_MODEL: `cpu_hardware` for a line of a CPU-role unit, `hardware` for the rest. No other command exports them." },
        .{ .key = "fetch_profile", .ty = "table", .default = "none", .required = false, .doc = "Free-form table passed to source prefetch commands as EB_PIPELINE_FETCH_PROFILE, serialised as JSON with sorted keys." },
        .{ .key = "package_env", .ty = "table of tables", .default = "{}", .required = false, .doc = "Environment per package name for this target, `[targets.package_env.<Name>]`; per key it wins over `modules.package_env`." },
        .{ .key = "build_types", .ty = "table of tables", .default = "{}", .required = false, .doc = "Per build type overrides, `[targets.build_types.<name>]`." },
    };
};

pub const Filesystems = struct {
    scratch: []const u8,
    tmp: []const u8,
    build_path: []const u8,
    job_dir: ?[]const u8 = null,
    source_paths: []const []const u8 = &.{},
    install_root: []const u8,
    export_install_vars: []const u8 = "single",
    log_root: []const u8,
    shard_dir: ?[]const u8 = null,
    read_only_installdir: bool = false,
    read_only_installdir_value: []const u8 = "1",
    configs_repo: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "scratch", .ty = "string", .default = "", .required = true, .doc = "Scratch root." },
        .{ .key = "tmp", .ty = "string", .default = "", .required = true, .doc = "EASYBUILD_TMPDIR. `{job_dir}` stands for `job_dir`, which gives each job a directory of its own." },
        .{ .key = "build_path", .ty = "string", .default = "", .required = true, .doc = "EASYBUILD_BUILDPATH. `{target}` expands to the target name, which gives each target a build directory of its own, and `{job_dir}` stands for `job_dir`, which gives each job one; no other placeholder is allowed." },
        .{ .key = "job_dir", .ty = "string", .default = "none", .required = false, .doc = "A directory that each Slurm job has to itself on its node, such as the node-local mount a prolog makes: `{job}` is the job id, which it must hold, and `{user}` the job's user. Each command resolves `{job_dir}` in `build_path` and `tmp` inside its job, from SLURM_JOB_ID and SLURM_JOB_USER (no user database is read), and exits 1 before it starts when the job has no such directory that its user owns and can write to, or when the name is a symbolic link. Needs `scheduler.kind = \"slurm\"`." },
        .{ .key = "source_paths", .ty = "array of string", .default = "[]", .required = false, .doc = "EASYBUILD_SOURCEPATH and EASYBUILD_SOURCEPATH_DATA entries, joined with `:`. EasyBuild searches all entries and downloads into the first. Use `{target}/{run_id}` there to separate concurrent downloads. In this path `:` in a run id becomes `~`. Stack file checks omit paths that require a run id." },
        .{ .key = "install_root", .ty = "string", .default = "", .required = true, .doc = "EASYBUILD_INSTALLPATH unless a target sets `site_prefix`." },
        .{ .key = "export_install_vars", .ty = "string", .default = "single", .required = false, .doc = "`single` exports EASYBUILD_INSTALLPATH; `split` exports EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES from the target's software and modules roots instead." },
        .{ .key = "log_root", .ty = "string", .default = "", .required = true, .doc = "Root of per-run log directories, `<log_root>/<log-stamp>/<target>/`." },
        .{ .key = "shard_dir", .ty = "string", .default = "<scratch>/shards", .required = false, .doc = "Output directory of `stack shard`; one subdirectory per run id. A resume preview writes into `.resume-preview/RUN_ID-resume-preview` under it." },
        .{ .key = "read_only_installdir", .ty = "boolean", .default = "false", .required = false, .doc = "EASYBUILD_READ_ONLY_INSTALLDIR." },
        .{ .key = "read_only_installdir_value", .ty = "string", .default = "1", .required = false, .doc = "Value exported as EASYBUILD_READ_ONLY_INSTALLDIR when `read_only_installdir` is set." },
        .{ .key = "configs_repo", .ty = "string", .default = "none", .required = false, .doc = "Exported as EB_PIPELINE_CONFIGS_REPO; EasyBuild refuses an EASYBUILD_ variable that is not one of its options." },
    };
};

pub const ListPolicy = struct {
    allowed_options: ?[]const []const u8 = null,
    refuse_written: []const []const u8 = &.{},
    easyconfig_trees: ?[]const []const u8 = null,
    require_module: bool = false,

    pub const fields = [_]FieldDoc{
        .{ .key = "allowed_options", .ty = "array of string", .default = "none", .required = false, .doc = "The options a build list line, or the `options` of an easystack entry, may carry, each with its leading dashes: `[\"--rebuild\", \"-f\", \"--force\"]`. A word matches as `NAME` or `NAME=VALUE` with exactly a listed `NAME`; an abbreviation that EasyBuild would complete is a different name. A line with any other option, with `--`, or with a second word that is not an option, is refused with exit 78 before any command starts, so a value is written `NAME=VALUE`. An empty array allows no option. The options that the pipeline adds, a `targets.select` option that `strip` removes, and `sources.extra_args` are not checked. Absent, every word of a line reaches `eb`." },
        .{ .key = "refuse_written", .ty = "array of string", .default = "[]", .required = false, .doc = "Options a line may not carry as it is written in the build list, though `allowed_options` lists them for what the pipeline adds: with `[\"-f\", \"--force\"]` a forced build comes only from `run --force`, which adds `-f` to the lines it names for one run, never from a flag left in the list. `plan` and `run` refuse a line written with one with exit 78 before any command starts. Names match as in `allowed_options`." },
        .{ .key = "easyconfig_trees", .ty = "array of string", .default = "none", .required = false, .doc = "When set, the easyconfig of a line is a file name without a directory, which EasyBuild finds on its robot path, or an absolute path without `..` under one of these absolute directories, compared as text. Any other is refused with exit 78 before any command starts. An empty array allows file names only. Absent, any path is accepted." },
        .{ .key = "require_module", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to count a line whose command exited 0 as built only when its module file is there afterwards: `<modules_root>/all/<Name>/<version>.lua`, or that name without `.lua`, the file a staged rebuild looks for. Without it the line is `failed`, with exit code 0 and a note, as after `--dry-run`, `--stop` or `--fetch` on the line. A dry run checks nothing. Needs easyconfig file names of the form `Name-version.eb` and a module naming scheme that writes that file." },
    };
};

pub const Admission = struct {
    enabled: bool = true,
    required: bool = false,
    quota_gpfs: ?[]const u8 = null,
    quota_user: ?[]const u8 = null,
    mmlsquota: ?[]const u8 = null,
    quota_json: ?[]const u8 = null,
    live_jobs_user: ?[]const u8 = null,
    live_jobs_skip: []const []const u8 = &.{},
    /// Removed in 0.11.0. Parsed so `check` can refuse it; never executed.
    quota_cmd: ?[]const u8 = null,
    /// Removed in 0.11.0. Parsed so `check` can refuse it; never executed.
    live_jobs_cmd: ?[]const u8 = null,
    lock: ?[]const u8 = null,
    lock_kind: []const u8 = "flock",
    reservations: ?[]const u8 = null,
    margin: ?u64 = null,
    unknown_reserve: ?u64 = null,
    default_footprint: ?u64 = null,
    job_id_env: []const u8 = "SLURM_JOB_ID",
    quota_total: ?u64 = null,
    footprints: ?[]const u8 = null,
    line_overhead: ?u64 = null,
    attempts: u32 = 5,
    wait_seconds: u64 = 60,
    max_wait_seconds: u64 = 600,
    anchor: []const []const u8 = &.{},
    anchor_wait_seconds: u64 = 3600,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "required", .ty = "boolean", .default = "false", .required = false, .doc = "When true, a missing quota source (`quota_gpfs` or `quota_json`) or `reservations` refuses the run with exit 78. When false, the phase is skipped as not configured." },
        .{ .key = "quota_gpfs", .ty = "string", .default = "none", .required = false, .doc = "GPFS file system whose user inode quota `stack admit` reads with `mmlsquota -u USER -Y FS`, without a shell: `stack admit --quota-gpfs`. Needs `quota_user`, and eb-stack 0.16.0 or later." },
        .{ .key = "quota_user", .ty = "string", .default = "none", .required = false, .doc = "The account whose quota is read: `stack admit --quota-user`." },
        .{ .key = "mmlsquota", .ty = "string", .default = "none", .required = false, .doc = "Absolute path of GPFS's mmlsquota: `stack admit --mmlsquota`. Required with `quota_gpfs`." },
        .{ .key = "quota_json", .ty = "string", .default = "none", .required = false, .doc = "A file that holds the quota as JSON, which something else keeps current: `stack admit --quota-json`. Not with `quota_gpfs`." },
        .{ .key = "live_jobs_user", .ty = "string", .default = "none", .required = false, .doc = "The account whose running jobs count: inside its lock `stack admit` runs `scheduler.squeue --all -h -t RUNNING -u USER -o %i:%j`, without a shell: `stack admit --live-jobs-user`. Without it every other job's reservation counts, including those of jobs that ended without removing theirs; `check` warns. Needs eb-stack 0.16.0 or later." },
        .{ .key = "live_jobs_skip", .ty = "array of string", .default = "[]", .required = false, .doc = "Job name prefixes whose jobs do not count as live, such as the phase jobs of a run whose anchor job holds their reservation: `stack admit --live-jobs-skip`, once each." },
        .{ .key = "quota_cmd", .ty = "string", .default = "none", .required = false, .doc = "Removed in 0.11.0: a shell command line, which eb-pipeline no longer has run. `check` refuses it; set `quota_gpfs` and `quota_user`, or `quota_json`." },
        .{ .key = "live_jobs_cmd", .ty = "string", .default = "none", .required = false, .doc = "Removed in 0.11.0: a shell command line, which eb-pipeline no longer has run. `check` refuses it; set `live_jobs_user` and `live_jobs_skip`." },
        .{ .key = "lock", .ty = "string", .default = "none", .required = false, .doc = "Lock file shared by all admission controllers; `run` also takes it to remove the job's reservation." },
        .{ .key = "lock_kind", .ty = "string", .default = "flock", .required = false, .doc = "`flock` or `posix`; must match the other lock holders." },
        .{ .key = "reservations", .ty = "string", .default = "none", .required = false, .doc = "Directory of reservations." },
        .{ .key = "margin", .ty = "integer", .default = "tool default", .required = false, .doc = "Inodes kept free." },
        .{ .key = "unknown_reserve", .ty = "integer", .default = "0", .required = false, .doc = "Inodes counted per live job that has no reservation record (`stack admit --unknown-reserve`)." },
        .{ .key = "default_footprint", .ty = "integer", .default = "none", .required = false, .doc = "Inode footprint of a unit when the shard plan gives none. Required when admission is enabled; `check` exits 2 without it." },
        .{ .key = "job_id_env", .ty = "string", .default = "SLURM_JOB_ID", .required = false, .doc = "Environment variable that holds the scheduler job id at run time. `run` refuses with exit 78 before any build when it is unset or not a positive integer without a leading zero; `plan` shows `${NAME}`." },
        .{ .key = "quota_total", .ty = "integer", .default = "none", .required = false, .doc = "Planning cap, passed to `stack shard --inode-quota`." },
        .{ .key = "footprints", .ty = "string", .default = "none", .required = false, .doc = "footprints.json for `stack shard --inode-footprints`." },
        .{ .key = "line_overhead", .ty = "integer", .default = "tool default", .required = false, .doc = "Inodes per build list line beyond its build tree." },
        .{ .key = "attempts", .ty = "integer", .default = "5", .required = false, .doc = "Admission attempts before the run is refused." },
        .{ .key = "wait_seconds", .ty = "integer", .default = "60", .required = false, .doc = "Seconds before the second attempt; doubles on each further attempt." },
        .{ .key = "max_wait_seconds", .ty = "integer", .default = "600", .required = false, .doc = "Upper bound of the wait between attempts." },
        .{ .key = "anchor", .ty = "array of string", .default = "[]", .required = false, .doc = "`sbatch` arguments of a job that `run` holds for the whole run, so that the run's reservations carry a job id that lives as long as the run: before any phase, `run` submits it (its batch script is `#!EB-PIPELINE anchor-hold`, no shell), waits until it runs, puts its id in `job_id_env`, and cancels it when the run ends. A dry run submits none." },
        .{ .key = "anchor_wait_seconds", .ty = "integer", .default = "3600", .required = false, .doc = "How long `run` waits for the anchor job to start before it refuses with 78." },
    };

    /// Whether the table names where `stack admit` reads the quota.
    pub fn observesQuota(self: *const Admission) bool {
        return self.quota_gpfs != null or self.quota_json != null;
    }
};

pub const Shards = struct {
    enabled: bool = true,
    count: u32 = 1,
    planner_exit_unsharded: i32 = 3,
    lift_cpu_prerequisites: bool = false,
    easyconfigs: []const []const u8 = &.{},
    weights: ?[]const u8 = null,
    installed_modules_dirs: []const []const u8 = &.{},
    installed_modules_dirs_from_env: []const []const u8 = &.{},
    easyconfigs_from_env: []const []const u8 = &.{},
    easyconfigs_repo: ?[]const u8 = null,
    build_robot_paths_from_env: []const []const u8 = &.{},
    easyconfigs_url: ?[]const u8 = null,
    easyconfigs_fallback_urls: []const []const u8 = &.{},
    easyconfigs_branch: []const u8 = "develop",
    git: ?[]const u8 = null,
    planning_module_dirs: []const []const u8 = &.{},
    planning_modulepath_match: []const []const u8 = &.{},
    planning_robot_paths: bool = false,
    prelude_batching: PreludeBatching = .waves,
    prelude_max_batch: u32 = 0,
    prelude_concurrency: u32 = 1,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "count", .ty = "integer", .default = "1", .required = false, .doc = "Most shards to plan. A count below 2 skips the phase and builds the list as one unit." },
        .{ .key = "planner_exit_unsharded", .ty = "integer", .default = "3", .required = false, .doc = "Exit code of `stack shard` that means the plan was built unsharded; the run continues unsharded." },
        .{ .key = "lift_cpu_prerequisites", .ty = "boolean", .default = "false", .required = false, .doc = "Passes `--lift-cpu-prerequisites` to `stack shard`." },
        .{ .key = "easyconfigs", .ty = "array of string", .default = "[]", .required = false, .doc = "Robot path trees for `stack shard --easyconfigs`; at least one is required when the phase is active." },
        .{ .key = "weights", .ty = "string", .default = "none", .required = false, .doc = "Build time table for `stack shard --weights`." },
        .{ .key = "installed_modules_dirs", .ty = "array of string", .default = "[]", .required = false, .doc = "Unique module trees counted as installed, `--installed-modules-dir`. `run` leaves out a tree that does not exist yet, with a WARN." },
        .{ .key = "installed_modules_dirs_from_env", .ty = "array of string", .default = "[]", .required = false, .doc = "Unique environment variables whose colon-separated values are appended to `installed_modules_dirs` at run time; `run` refuses with exit 78 when one is unset, an empty value adds nothing, and `plan` shows `${NAME}`." },
        .{ .key = "easyconfigs_from_env", .ty = "array of string", .default = "[]", .required = false, .doc = "Unique environment variables whose colon-separated values are appended to `easyconfigs` at run time, as `installed_modules_dirs_from_env` is to its key." },
        .{ .key = "easyconfigs_repo", .ty = "string", .default = "none", .required = false, .doc = "An easybuild-easyconfigs repository holding the commits of `--from-commit` lines: `stack shard --easyconfigs-repo` with `--materialize`. Needs `build_robot_paths_from_env`." },
        .{ .key = "build_robot_paths_from_env", .ty = "array of string", .default = "[]", .required = false, .doc = "Unique environment variables whose colon-separated values are EasyBuild's robot paths on the build host, in EasyBuild's order: `stack shard --build-robot-path`, once each, with `easyconfigs_repo`." },
        .{ .key = "easyconfigs_url", .ty = "string", .default = "none", .required = false, .doc = "Where `easyconfigs_repo` comes from: before `stack shard` runs, the shard phase clones it from here when it is missing (blobless, `easyconfigs_branch` only) and fetches each commit a `--from-commit` line pins that it lacks, under a lock on `<easyconfigs_repo>.lock`. A pin that is not a full 40-digit commit stops the phase with 78. Needs `easyconfigs_repo`." },
        .{ .key = "easyconfigs_fallback_urls", .ty = "array of string", .default = "[]", .required = false, .doc = "Where to fetch a pinned commit that `easyconfigs_url` does not have, in order." },
        .{ .key = "easyconfigs_branch", .ty = "string", .default = "develop", .required = false, .doc = "The branch a new clone of `easyconfigs_url` takes." },
        .{ .key = "git", .ty = "string", .default = "none", .required = false, .doc = "Absolute path of the git program the shard phase clones and fetches `easyconfigs_repo` with; required with `easyconfigs_url`. It runs without the host's system and global git configuration." },
        .{ .key = "planning_module_dirs", .ty = "array of string", .default = "[]", .required = false, .doc = "Installed module trees read in the shard phase's own environment, with its modules loaded: `${NAME}` is the variable's value there. A tree whose variable is unset or empty, or that is not a directory, is left out; an entry that ends in `/modules` stands for its `all` tree." },
        .{ .key = "planning_modulepath_match", .ty = "array of string", .default = "[]", .required = false, .doc = "Patterns, as fnmatch(3) reads them (`*` matches `/` too), for the `MODULEPATH` entries of the shard phase's environment that are installed module trees, as `planning_module_dirs` are." },
        .{ .key = "planning_robot_paths", .ty = "boolean", .default = "false", .required = false, .doc = "Read EasyBuild's robot paths with `eb --show-config` in the shard phase's environment: appended to `easyconfigs` last first (the last tree wins in `stack shard`, the first in EasyBuild), and with `easyconfigs_repo` given to `--build-robot-path` in EasyBuild's order." },
        .{ .key = "prelude_batching", .ty = "string", .default = "waves", .required = false, .doc = "How `cpu-prerequisites` and `prelude` lines share scheduler allocations: `waves` (default) groups each independent dependency wave from `plan.json` into one allocation (or all lines of the unit into one allocation when `plan.json` omits `waves`); `unit` runs all waves of a prelude unit inside one allocation with wave barriers between waves; `line` keeps one allocation per line." },
        .{ .key = "prelude_max_batch", .ty = "integer", .default = "0", .required = false, .doc = "Maximum lines per grouped `cpu-prerequisites` or `prelude` allocation; `0` places no cap beyond the wave or unit boundary." },
        .{ .key = "prelude_concurrency", .ty = "integer", .default = "1", .required = false, .doc = "Independent lines from the same dependency wave to build concurrently inside one grouped `cpu-prerequisites` or `prelude` allocation. Values above `1` divide `EASYBUILD_PARALLEL` across concurrent builds and isolate `EASYBUILD_BUILDPATH` per line; clamped to `1` when `plan.json` omits `waves`." },
    };
};

pub const OfflineAsset = struct {
    path: []const u8,
    url: []const u8,
    sha256: []const u8,
    consumer: []const u8,
    local_name: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "path", .ty = "string", .default = "", .required = true, .doc = "Local file to copy after its SHA-256 is checked." },
        .{ .key = "url", .ty = "string", .default = "", .required = true, .doc = "Upstream URL recorded in the bundle manifest." },
        .{ .key = "sha256", .ty = "string", .default = "", .required = true, .doc = "Expected lowercase SHA-256 of `path`." },
        .{ .key = "consumer", .ty = "string", .default = "", .required = true, .doc = "Test, package or command that consumes the asset." },
        .{ .key = "local_name", .ty = "string", .default = "file name of path", .required = false, .doc = "Portable name recorded in the manifest." },
    };
};

pub const ForeignInput = struct {
    source: []const u8,
    format: []const u8,
    toolchain: []const u8,

    pub const fields = [_]FieldDoc{
        .{ .key = "source", .ty = "string", .default = "", .required = true, .doc = "Foreign recipe or package metadata passed to `eb-stack package inspect --source`." },
        .{ .key = "format", .ty = "string", .default = "", .required = true, .doc = "Format passed to `eb-stack package inspect --format`." },
        .{ .key = "toolchain", .ty = "string", .default = "", .required = true, .doc = "Toolchain passed to `eb-stack package inspect --toolchain`." },
    };
};

pub const CacheFile = struct {
    recipe: []const u8,
    name: []const u8,
    bytes: u64,
    sha256: []const u8,

    pub const fields = [_]FieldDoc{
        .{ .key = "recipe", .ty = "string", .default = "", .required = true, .doc = "Exact easyconfig basename, including .eb, for which the site approves this file." },
        .{ .key = "name", .ty = "string", .default = "", .required = true, .doc = "Relative name below the EasyBuild source directory." },
        .{ .key = "bytes", .ty = "integer", .default = "", .required = true, .doc = "Exact size in bytes." },
        .{ .key = "sha256", .ty = "string", .default = "", .required = true, .doc = "Expected SHA-256 from a trusted source, in lowercase hexadecimal." },
    };
};

pub const SourceCache = struct {
    root: []const u8,
    tree: []const u8,
    mode: []const u8 = "read-only",
    publish_for: []const []const u8 = default_publishers,
    files: []const CacheFile = &.{},

    pub const default_publishers: []const []const u8 = &.{"production"};

    pub const fields = [_]FieldDoc{
        .{ .key = "publish_for", .ty = "array of string", .default = "[\"production\"]", .required = false, .doc = "Only these build types may publish in read-write mode. Other types verify and restore private copies." },
        .{ .key = "root", .ty = "string", .default = "", .required = true, .doc = "Absolute directory for objects and release views. Keep it outside the EasyBuild search path." },
        .{ .key = "tree", .ty = "string", .default = "", .required = true, .doc = "Stable release identifier for the view, independent of job names." },
        .{ .key = "mode", .ty = "string", .default = "read-only", .required = false, .doc = "off, read-only or read-write. Only read-write publishes verified copies." },
        .{ .key = "files", .ty = "array of table", .default = "[]", .required = false, .doc = "Approved recipe inputs. Other downloads stay private." },
    };
};

pub const Sources = struct {
    enabled: bool = true,
    prefetch: bool = true,
    cache: ?SourceCache = null,
    extra_args: []const []const u8 = &.{},
    alloc: ?[]const u8 = null,
    easyconfigs: []const []const u8 = &.{},
    assets: []const OfflineAsset = &.{},
    foreign: []const ForeignInput = &.{},
    offline_wrapper: []const []const u8 = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "prefetch", .ty = "boolean", .default = "true", .required = false, .doc = "Run `eb --fetch --robot` for every list line before building." },
        .{ .key = "cache", .ty = "table", .default = "none", .required = false, .doc = "Restore approved inputs by digest into a private directory before fetching." },
        .{ .key = "extra_args", .ty = "array of string", .default = "[]", .required = false, .doc = "Extra arguments for the prefetch command, after the line's own. `--disable-robot` drops `--robot`, so a line fetches its own sources only; a line's `--robot=PATH` moves to the front of `--robot-paths`." },
        .{ .key = "alloc", .ty = "string", .default = "phase_defaults.short", .required = false, .doc = "Launch arguments of each prefetch command, such as a partition meant for downloads and a time limit a large bundle's sources fit in; unset, those of the `short` role." },
        .{ .key = "easyconfigs", .ty = "array of string", .default = "[]", .required = false, .doc = "Robot trees passed to `eb-stack stack order` and `stack files` when `--offline-bundle` is set." },
        .{ .key = "assets", .ty = "array of table", .default = "[]", .required = false, .doc = "Local test and runtime assets copied into an offline bundle after their configured SHA-256 values are checked." },
        .{ .key = "foreign", .ty = "array of table", .default = "[]", .required = false, .doc = "Foreign package inputs inspected by `eb-stack package inspect` when an offline bundle is made." },
        .{ .key = "offline_wrapper", .ty = "array of string", .default = "[]", .required = false, .doc = "Command and arguments placed before admission, build, check, cache, log and notification commands when `run --require-offline` is set. The wrapper must refuse network access and end with any separator it needs before the command." },
    };
};

pub const Eessi = struct {
    enabled: bool = true,
    site_install: bool = false,
    bootstrap_modulepath: ?[]const u8 = null,
    cpu_override_var: []const u8 = "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
    accel_override_var: []const u8 = "EESSI_ACCELERATOR_TARGET_OVERRIDE",
    hooks_chain: ?[]const u8 = null,
    accel_match: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to ignore the table." },
        .{ .key = "site_install", .ty = "boolean", .default = "false", .required = false, .doc = "Exports EESSI_SITE_INSTALL=1." },
        .{ .key = "bootstrap_modulepath", .ty = "string", .default = "none", .required = false, .doc = "Exported as EESSI_SITE_BOOTSTRAP_MODULEPATH; the module wrapper puts it on MODULEPATH after module purge." },
        .{ .key = "cpu_override_var", .ty = "string", .default = "EESSI_SOFTWARE_SUBDIR_OVERRIDE", .required = false, .doc = "Variable that carries the target's `cpu_target`." },
        .{ .key = "accel_override_var", .ty = "string", .default = "EESSI_ACCELERATOR_TARGET_OVERRIDE", .required = false, .doc = "Variable that carries the target's `accel_target`." },
        .{ .key = "hooks_chain", .ty = "string", .default = "none", .required = false, .doc = "EasyBuild hooks file that every prefetch and build command gets as `--hooks=`, in place of a line's own `--hooks`, whose file is exported as EB_SITE_HOOKS. A line's `--hooks` would otherwise replace the EESSI hooks that EESSI-extend sets; the chain file runs both." },
        .{ .key = "accel_match", .ty = "string", .default = "none", .required = false, .doc = "Text in an easyconfig's name, such as `-CUDA-`, that puts the line in the accelerator tree: with it, a target with an `accel_target` exports EESSI_ACCELERATOR_INSTALL=1 only for the lines whose easyconfig contains it, and the other lines install into the CPU tree. Without it, every line of such a target gets EESSI_ACCELERATOR_INSTALL=1." },
    };
};

/// Settings a site adds to a module it does not build, one `[[modules.env]]` entry.
pub const ModuleEnv = struct {
    module: []const u8,
    provider: ?[]const u8 = null,
    reason: []const u8,
    set: StringMap,

    pub const fields = [_]FieldDoc{
        .{ .key = "module", .ty = "string", .default = "", .required = true, .doc = "Module name glob, `Name/version` with `*` and `?`, matched against each module of the cache projection, such as `OpenMPI/*`." },
        .{ .key = "provider", .ty = "string", .default = "none", .required = false, .doc = "Projection provider key (`providers[].key` in the cache configuration) whose modules may match; without it, every provider." },
        .{ .key = "reason", .ty = "string", .default = "", .required = true, .doc = "Why the site adds the settings, one line, such as a ticket; written into the module as a comment." },
        .{ .key = "set", .ty = "table", .default = "", .required = true, .doc = "Variables the module sets, appended to its projected modulefile as `setenv` lines, so Lmod sets them on load and unsets them on unload, as for any line of the module." },
    };
};

pub const Modules = struct {
    init: []const []const u8 = &.{},
    unuse_path: bool = false,
    lmod_cmd: ?[]const u8 = null,
    /// Removed in 0.11.0. Parsed so validation can refuse it; never executed.
    shell: ?[]const u8 = null,
    /// Removed in 0.11.0. Parsed so validation can refuse it; never sourced.
    shell_init: ?[]const u8 = null,
    eessi: ?Eessi = null,
    package_env: NestedStringMap = .{},
    env: []const ModuleEnv = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "init", .ty = "array of string", .default = "[]", .required = false, .doc = "Modules loaded, in order, after `module purge` in every EasyBuild phase and around `stack shard`, one name per entry, without white space. May be empty." },
        .{ .key = "unuse_path", .ty = "boolean", .default = "false", .required = false, .doc = "Clears MODULEPATH before the purge and before loading `init`, so the first `init` module needs an absolute path." },
        .{ .key = "lmod_cmd", .ty = "string", .default = "none", .required = false, .doc = "Lmod command, its `libexec/lmod`, that loads `init` on the node that runs a step, through Lmod's JSON interface (`lmod json load ...`); without it, the step's LMOD_CMD. Lmod 8.4 or later." },
        .{ .key = "shell", .ty = "string", .default = "none", .required = false, .doc = "Removed in 0.11.0 and refused: eb-pipeline runs no shell around a step; modules load through `lmod_cmd`." },
        .{ .key = "shell_init", .ty = "string", .default = "none", .required = false, .doc = "Removed in 0.11.0 and refused: nothing sources a file before a step. Set `lmod_cmd` for a job without LMOD_CMD, and `build_wrappers` for a command that wraps one line's build." },
        .{ .key = "eessi", .ty = "table", .default = "none", .required = false, .doc = "EESSI site layer." },
        .{ .key = "package_env", .ty = "table of tables", .default = "{}", .required = false, .doc = "Environment per package name, `[modules.package_env.<Name>]`, exported for lines of that package." },
        .{ .key = "env", .ty = "array of tables", .default = "[]", .required = false, .doc = "Settings for modules the site does not build, `[[modules.env]]`: passed to the cache finaliser as `projection.module_env` of its bound configuration (EB_PIPELINE_CACHE_MODULE_ENV), for the projection to write into the modules each entry matches." },
    };
};

pub const CacheTarget = struct {
    target: []const u8,
    config: []const u8,
    config_sha256: ?[]const u8 = null,
    alloc: ?[]const u8 = null,
    init_module: ?[]const u8 = null,
    keep_env: []const []const u8 = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "target", .ty = "string", .default = "", .required = true, .doc = "Name of a `[[targets]]` entry." },
        .{ .key = "config", .ty = "string", .default = "", .required = true, .doc = "Cache configuration file; EB_PIPELINE_CACHE_CONFIG." },
        .{ .key = "config_sha256", .ty = "string", .default = "none", .required = false, .doc = "SHA-256 of `config`, 64 lowercase hex digits; required with `[caches] finalize`, which hands the finaliser a private copy with this digest." },
        .{ .key = "alloc", .ty = "string", .default = "phase_defaults.cache", .required = false, .doc = "Launch arguments of the cache phase." },
        .{ .key = "init_module", .ty = "string", .default = "none", .required = false, .doc = "EB_PIPELINE_CACHE_INIT_MODULE." },
        .{ .key = "keep_env", .ty = "array of string", .default = "[]", .required = false, .doc = "Variables that loading the init module must leave as they were, with `[caches] finalize`; a change refuses the phase." },
    };
};

pub const Checks = struct {
    enabled: bool = true,
    command: ?[]const u8 = null,
    when: []const u8 = "clean",

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "command", .ty = "string", .default = "none", .required = false, .doc = "Test command, split on whitespace with quotes honoured, run once on the short launch line after a clean build. Without it the phase is not configured." },
        .{ .key = "when", .ty = "string", .default = "clean", .required = false, .doc = "`clean` runs after every clean build. `staged` runs only when the list rebuilds an installed module; otherwise the phase is not configured." },
    };
};

pub const Caches = struct {
    enabled: bool = true,
    command: ?[]const u8 = null,
    finalize: []const []const u8 = &.{},
    bindings: ?[]const u8 = null,
    bindings_sha256: ?[]const u8 = null,
    init_module: ?[]const u8 = null,
    modules: []const []const u8 = &.{},
    targets: []const CacheTarget = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "command", .ty = "string", .default = "none", .required = false, .doc = "Cache writer, run once per run for the selected target with EB_PIPELINE_CACHE_* in the environment. Without it or `finalize` the phase is not configured." },
        .{ .key = "finalize", .ty = "array of string", .default = "[]", .required = false, .doc = "Cache finaliser argv, in place of `command`, run through `exec cache-finalize`: module purge, the init module, `modules`, then the pinned configuration's private copy. `${NAME}` in a word expands from the environment after the loads; the program is an absolute path or starts with `${`." },
        .{ .key = "bindings", .ty = "string", .default = "none", .required = false, .doc = "EB_PIPELINE_CACHE_BINDINGS." },
        .{ .key = "bindings_sha256", .ty = "string", .default = "none", .required = false, .doc = "SHA-256 of `bindings`; required with `finalize` when `bindings` is set." },
        .{ .key = "init_module", .ty = "string", .default = "none", .required = false, .doc = "Default EB_PIPELINE_CACHE_INIT_MODULE for entries that set none." },
        .{ .key = "modules", .ty = "array of string", .default = "[]", .required = false, .doc = "Modules `finalize` loads after the init module, in order." },
        .{ .key = "targets", .ty = "array of table", .default = "[]", .required = false, .doc = "`[[caches.targets]]` entries." },
    };
};

pub const Rotate = struct {
    compress_after_days: u32,
    delete_after_days: ?u32 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "compress_after_days", .ty = "integer", .default = "", .required = true, .doc = "`eb-keep-logs rotate --compress-after`." },
        .{ .key = "delete_after_days", .ty = "integer", .default = "none", .required = false, .doc = "`eb-keep-logs rotate --delete-after`; greater than compress_after_days." },
    };
};

pub const Logs = struct {
    enabled: bool = true,
    keep_failed: bool = true,
    rotate: ?Rotate = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "keep_failed", .ty = "boolean", .default = "true", .required = false, .doc = "Run `eb-keep-logs failed` after a failed line, with EASYBUILD_OUTPUT_STYLE=basic so that `eb --last-log` prints the log path on one line." },
        .{ .key = "rotate", .ty = "table", .default = "none", .required = false, .doc = "Run `eb-keep-logs rotate <log_root>` at the end of the run, with TZ=UTC: run directories are named in UTC. Only a run that ends with no other run under log_root live rotates: each run holds `<log_root>/.eb-pipeline-rotate.lock` shared, and rotates when it can take it alone. Where `eb-keep-logs --help` lists `--lock-timeout`, the rotate passes `--lock-timeout 0`, and while another rotate holds `<log_root>/.eb-keep-logs-rotate.lock` it changes nothing and exits 75, recorded as skipped." },
    };
};

pub const Rebuild = struct {
    enabled: bool = true,
    staged: bool = true,
    state_root: ?[]const u8 = null,
    lock_timeout: u64 = 600,
    backend: []const u8 = "auto",
    grace_hours: ?u32 = null,
    prepare: ?[]const u8 = null,
    ledger_config: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the phase." },
        .{ .key = "staged", .ty = "boolean", .default = "true", .required = false, .doc = "Route a line through `eb-staged-rebuild run` when it carries `--rebuild`, `-f` or `--force` as a whole option and its module is already installed. A target can override this with `staged`." },
        .{ .key = "state_root", .ty = "string", .default = "tool default", .required = false, .doc = "`--state-root`. `{target}` expands to the target name, which gives each target a state root and a lock of its own; `check` refuses it when two staged targets share a software root, and any other placeholder. Unset, eb-staged-rebuild takes EB_STAGED_REBUILD_STATE_ROOT, which a module can set where eb-pipeline cannot see it, else `.eb-staged-rebuild` next to the software tree." },
        .{ .key = "lock_timeout", .ty = "integer", .default = "600", .required = false, .doc = "`--lock-timeout`: seconds a staged line waits for the state root's lock, which another eb-staged-rebuild holds for the whole of its build and publish; 0 refuses at once. A line whose wait runs out is `refused`." },
        .{ .key = "backend", .ty = "string", .default = "auto", .required = false, .doc = "`auto`, `bwrap`, `userns` or `installpath`." },
        .{ .key = "grace_hours", .ty = "integer", .default = "tool default", .required = false, .doc = "`--grace-hours`." },
        .{ .key = "prepare", .ty = "string", .default = "none", .required = false, .doc = "Executable passed as `--prepare`. Without it and with `[licences.gids]`, eb-pipeline is the preparation program (`exec staged-prepare`): a licensed line's staged tree and module file get its group and lose others' access before the swap." },
        .{ .key = "ledger_config", .ty = "string", .default = "none", .required = false, .doc = "JSON file passed as `--ledger-config`. A target can override this with `ledger_config`." },
    };
};

pub const LicenceRequired = struct {
    software: []const []const u8 = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "software", .ty = "array of string", .default = "[]", .required = false, .doc = "Package names that must each have a group, a threshold or an exemption." },
    };
};

pub const Licences = struct {
    enabled: bool = true,
    enforce: bool = true,
    groups: StringMap = .{},
    below_version: StringMap = .{},
    required: ?LicenceRequired = null,
    exempt: []const []const u8 = &.{},
    evidence: StringMap = .{},
    audit_roots: []const []const u8 = &.{},
    env: NestedStringMap = .{},
    gids: U32Map = .{},
    apply: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to skip the gate." },
        .{ .key = "enforce", .ty = "boolean", .default = "true", .required = false, .doc = "Run the gate: every required name needs a group, a threshold or an exemption, and an empty configuration is refused." },
        .{ .key = "groups", .ty = "table of string", .default = "{}", .required = false, .doc = "Package name to unix group, exported as EB_PIPELINE_LICENCE_GROUP for lines of that package." },
        .{ .key = "below_version", .ty = "table of string", .default = "{}", .required = false, .doc = "Package name to version; the group applies below that version only." },
        .{ .key = "required", .ty = "table", .default = "none", .required = false, .doc = "Independent second list of licensed packages." },
        .{ .key = "exempt", .ty = "array of string", .default = "[]", .required = false, .doc = "Required names that deliberately have no group." },
        .{ .key = "evidence", .ty = "table of string", .default = "{}", .required = false, .doc = "Package name to a string its own licence check compiles into its binaries, such as the revoked-keys path. `check --installed` calls a version at or above `below_version` exempt only when a file under its `bin/` holds it." },
        .{ .key = "audit_roots", .ty = "array of string", .default = "[]", .required = false, .doc = "Absolute software trees `check --installed` reads when it names none; `*` in a component matches any name that does not start with `.`. Each tree's sibling `logs` directory is read too." },
        .{ .key = "env", .ty = "table of tables", .default = "{}", .required = false, .doc = "Environment per package name, `[licences.env.<Name>]`." },
        .{ .key = "gids", .ty = "table of integer", .default = "{}", .required = false, .doc = "Unix group name to its numeric id, for every group of `groups`. With it and no `apply`, eb-pipeline applies the licence permissions itself after the build of every licensed line (`exec licence-apply`); no group database of the node is read." },
        .{ .key = "apply", .ty = "string", .default = "none", .required = false, .doc = "Command run after the build of every line whose package is in `groups` or `[licences.required]`, whatever the line's result, with EB_PIPELINE_LICENCE_GROUP (absent when the package has no group at that version), EB_PIPELINE_LINE_STATUS, EB_PIPELINE_LINE_EXIT, EB_PIPELINE_EASYCONFIG and EB_PIPELINE_LINE_OPTIONS. It applies the site's permissions to what the line installed. A non-zero status fails the line." },
    };
};

/// Where `run` keeps the easyblocks that `--include-easyblocks-from-commit` lines pin.
pub const EasyblocksPins = struct {
    cache: []const u8,
    url: []const u8,
    git: []const u8,
    timeout_seconds: u64 = 120,

    pub const fields = [_]FieldDoc{
        .{ .key = "cache", .ty = "string", .default = "", .required = true, .doc = "Absolute directory that holds one blobless bare repository per `url` and the files each pinned commit adds or changes, under `files/<commit>/`." },
        .{ .key = "url", .ty = "string", .default = "", .required = true, .doc = "The easybuild-easyblocks repository the commits are fetched from: `https://`, `ssh://` or `file://`." },
        .{ .key = "git", .ty = "string", .default = "", .required = true, .doc = "Absolute path of the git program; it runs without the host's system and global git configuration." },
        .{ .key = "timeout_seconds", .ty = "integer", .default = "120", .required = false, .doc = "The longest one git command may take." },
    };
};

/// A source tarball built from the recipe repository's own tracked files.
pub const BuiltSource = struct {
    tree: []const u8,
    tarball: []const u8,
    top: []const u8,
    mtime: u64,
    recipes: []const u8,
    git: []const u8,

    pub const fields = [_]FieldDoc{
        .{ .key = "tree", .ty = "string", .default = "", .required = true, .doc = "Directory of `filesystems.configs_repo`, relative to it, whose files at `HEAD` the tarball holds." },
        .{ .key = "tarball", .ty = "string", .default = "", .required = true, .doc = "The committed tarball, relative to `filesystems.configs_repo`." },
        .{ .key = "top", .ty = "string", .default = "", .required = true, .doc = "Name of the one directory the tarball holds the files under." },
        .{ .key = "mtime", .ty = "integer", .default = "", .required = true, .doc = "Modification time of every member, in seconds since 1970." },
        .{ .key = "recipes", .ty = "string", .default = "", .required = true, .doc = "Directory, relative to `filesystems.configs_repo`, whose `.eb` files that name the tarball declare its SHA-256; one of them has to name it." },
        .{ .key = "git", .ty = "string", .default = "", .required = true, .doc = "Absolute path of the git program `git archive` runs from; it runs without the host's system and global git configuration." },
    };
};

/// What `run` does with variables of its own environment before it starts anything.
pub const EnvironmentPolicy = struct {
    refuse: []const []const u8 = &.{},
    drop: []const []const u8 = &.{},
    keep: []const []const u8 = &.{},
    set: StringMap = .{},

    pub const fields = [_]FieldDoc{
        .{ .key = "refuse", .ty = "array of string", .default = "[]", .required = false, .doc = "Variables that stop `run` with 78 when they are set and not empty: each loads code into the programs a run starts, such as `LD_PRELOAD` or `PYTHONSTARTUP`, which the build account's environment does not set." },
        .{ .key = "drop", .ty = "array of string", .default = "[]", .required = false, .doc = "Variables `run` removes from its own environment, and so from every command it starts, with a WARN for each that was set, such as `PYTHONPATH` or `EASYBUILD_HOOKS`." },
        .{ .key = "keep", .ty = "array of string", .default = "[]", .required = false, .doc = "Variables `run` takes from the environment of the job, such as `HOME` or `USER`. With `keep` or `set` given, `run` removes every other variable of its own environment before it starts anything, so the commands it starts see what the site file names and nothing the job happened to inherit." },
        .{ .key = "set", .ty = "table", .default = "{}", .required = false, .doc = "Variables `run` sets in its own environment, by name and value, such as `MODULEPATH` or `PATH`: the environment a login shell would have given, written down. A name here is not also in `keep`, `refuse` or `drop`." },
    };
};

/// What `--build-type NAME` changes over the whole site file, from `[build_types.NAME]`.
pub const SiteBuildType = struct {
    install_root: ?[]const u8 = null,
    set: []const TomlPair = &.{},
    refuse_text: []const []const u8 = &.{},
    refuse_options: []const []const u8 = &.{},
    refuse_easyconfigs: []const []const u8 = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "install_root", .ty = "string", .default = "none", .required = false, .doc = "Sets `filesystems.install_root`, and in every target the `site_prefix`, `software_root`, `modules_root` and `fetch_profile.software_prefix` it sets, to this path: one root for every install of the build type." },
        .{ .key = "set", .ty = "table", .default = "{}", .required = false, .doc = "Values set over the file by dotted key, after `install_root`: `\"caches.enabled\" = false`. A key reaches tables only, never into `targets`; `site.env_overrides` and `build_types` are not set here." },
        .{ .key = "refuse_text", .ty = "array of string", .default = "[]", .required = false, .doc = "Text no value of the result may hold, such as the name of the production tree: a value left behind is a usage error that names its key." },
        .{ .key = "refuse_options", .ty = "array of string", .default = "[]", .required = false, .doc = "Patterns, `fnmatch(3)`, of option names a list line may not carry in this build type, such as `--installp*`: matched against each `--word` of a line, before any `=`." },
        .{ .key = "refuse_easyconfigs", .ty = "array of string", .default = "[]", .required = false, .doc = "Patterns, `fnmatch(3)`, of easyconfig file names this build type does not build, matched against the file name of each line." },
    };
};

/// Ordered map from build-type name to `SiteBuildType`.
pub const SiteBuildTypeMap = struct {
    entries: []Entry = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: SiteBuildType,
    };

    pub fn get(self: SiteBuildTypeMap, key: []const u8) ?*const SiteBuildType {
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.key, key)) return &e.value;
        }
        return null;
    }
};

/// True when `[build_types.*.set]` may write `key`. The key stays in tables:
/// it does not enter `targets` or `build_types`, and it does not set
/// `site.env_overrides`. A numeric segment would index an array.
pub fn buildTypeSetKeyOk(key: []const u8) bool {
    if (key.len == 0) return false;
    if (std.mem.eql(u8, key, "site.env_overrides") or std.mem.startsWith(u8, key, "site.env_overrides.")) return false;
    var it = std.mem.splitScalar(u8, key, '.');
    const first = it.next() orelse return false;
    if (first.len == 0 or std.mem.eql(u8, first, "targets") or std.mem.eql(u8, first, "build_types")) return false;
    if (segmentIndexesArray(first)) return false;
    while (it.next()) |p| {
        if (p.len == 0 or segmentIndexesArray(p)) return false;
    }
    return true;
}

fn segmentIndexesArray(p: []const u8) bool {
    for (p) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// The release binaries `install` puts in place and `install --verify` checks.
pub const Install = struct {
    root: []const u8,
    proxy: ?[]const u8 = null,
    asset_dir: ?[]const u8 = null,
    timeout_seconds: u64 = 600,
    tools: []const InstallTool = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "root", .ty = "string", .default = "", .required = true, .doc = "Absolute directory each tool goes under, as `<root>/<name>/<version>/<name>`." },
        .{ .key = "proxy", .ty = "string", .default = "none", .required = false, .doc = "HTTP proxy URL each download goes through, such as `http://proxy:3128`; without it none is used, whatever the environment says." },
        .{ .key = "asset_dir", .ty = "string", .default = "none", .required = false, .doc = "Directory that holds the assets, each under the last part of its URL, read in place of downloading them: for a host without network access." },
        .{ .key = "timeout_seconds", .ty = "integer", .default = "600", .required = false, .doc = "Longest one download may take." },
        .{ .key = "tools", .ty = "array of table", .default = "[]", .required = false, .doc = "The pinned tools, `[[install.tools]]`." },
    };
};

/// One pinned release binary.
pub const InstallTool = struct {
    name: []const u8,
    version: []const u8,
    url: []const u8,
    sha256: []const u8,
    member: ?[]const u8 = null,
    program_sha256: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "name", .ty = "string", .default = "", .required = true, .doc = "The tool's name: its directory, and the file name of the program." },
        .{ .key = "version", .ty = "string", .default = "", .required = true, .doc = "Its version: a directory under the name, and text `<program> --version` must print." },
        .{ .key = "url", .ty = "string", .default = "", .required = true, .doc = "The `https://` URL of the release asset." },
        .{ .key = "sha256", .ty = "string", .default = "", .required = true, .doc = "SHA-256 of the asset, in lowercase hex, pinned here and never fetched beside it." },
        .{ .key = "member", .ty = "string", .default = "none", .required = false, .doc = "Path of the program inside a `.tar.xz` asset, read without extracting anything else; absent when the asset is the program." },
        .{ .key = "program_sha256", .ty = "string", .default = "none", .required = false, .doc = "SHA-256 of the program taken out of the archive; required with `member`, and only then." },
    };
};

pub const Notify = struct {
    enabled: bool = true,
    webhook: ?[]const u8 = null,
    webhook_env: ?[]const u8 = null,
    when: []const u8 = "always",
    timeout_seconds: u64 = 10,
    curl: []const u8 = "curl",

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to send nothing." },
        .{ .key = "webhook", .ty = "string", .default = "none", .required = false, .doc = "`http://` or `https://` URL each run POSTs its run directory's `summary.json` to, once it has written it. A secret: eb-pipeline prints only its scheme and host. Set this or `webhook_env`." },
        .{ .key = "webhook_env", .ty = "string", .default = "none", .required = false, .doc = "Environment variable that holds the URL, read when the run ends, which keeps the URL out of the site file. Set this or `webhook`." },
        .{ .key = "when", .ty = "string", .default = "always", .required = false, .doc = "`always`, or `problems` to POST only after a run whose exit code is not 0." },
        .{ .key = "timeout_seconds", .ty = "integer", .default = "10", .required = false, .doc = "Longest the POST may take. A POST that fails or times out is a warning; the run's exit code stays as it was." },
        .{ .key = "curl", .ty = "string", .default = "curl", .required = false, .doc = "curl that sends the POST; it reads the URL on its standard input, so the URL is in no process's arguments." },
    };
};

pub const AbiDrift = struct {
    enabled: bool = false,
    probe: ProbeMap = .{},
    providers: StringListMap = .{},

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to compare a host ABI fingerprint during `watch`; false leaves `watch` byte-identical to earlier behavior." },
        .{ .key = "probe", .ty = "table of array of string", .default = "{}", .required = false, .doc = "One command per fingerprint field, as a program and its arguments: `glibc = [\"ldd\", \"--version\"]`; `watch` runs each in the target environment, with no shell, and stores the field's trimmed standard output." },
        .{ .key = "providers", .ty = "table of array of string", .default = "{}", .required = false, .doc = "One list of provider easyconfig file names per field; when a field changes, `watch` gives these names to `eb-stack rebuild-set --changed`." },
    };
};

pub const Watch = struct {
    enabled: bool = true,
    state_dir: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    modules_dirs: []const []const u8 = &.{},
    easyconfigs: []const []const u8 = &.{},
    rebuild_review: bool = true,
    abi_drift: ?AbiDrift = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to record nothing and refuse `watch`." },
        .{ .key = "state_dir", .ty = "string", .default = "<install prefix>/.eb-pipeline-watch", .required = false, .doc = "Directory of `<target>.json`, which holds what each recorded install of the target was built against; `{target}` is the target's name." },
        .{ .key = "repository", .ty = "string", .default = "EESSI_CVMFS_REPO", .required = false, .doc = "Directory whose CVMFS `user.revision` attribute is read; while it stays at the recorded revision, `watch` compares no modules." },
        .{ .key = "modules_dirs", .ty = "array of string", .default = "EESSI_MODULEPATH, EESSI_MODULEPATH_ACCEL", .required = false, .doc = "EESSI module trees, in order, in place of the ones the module environment sets, as for a fixture tree." },
        .{ .key = "easyconfigs", .ty = "array of string", .default = "$EBROOTEASYBUILD/easybuild/easyconfigs", .required = false, .doc = "Easyconfig trees `watch` gives `eb-stack stack shard` under EESSI's and the target's, where it finds the easyconfig of a vanished EESSI module, as EasyBuild's robot does." },
        .{ .key = "rebuild_review", .ty = "boolean", .default = "true", .required = false, .doc = "Rebuild an install when a dependency `eb-stack rebuild-set` classes `review`, such as one only its build used, changed or vanished; false keeps it and warns." },
        .{ .key = "abi_drift", .ty = "table", .default = "none", .required = false, .doc = "Opt-in host ABI drift checks for `watch`, with one probe command per field and one provider easyconfig list per field." },
    };
};

pub const Sbom = struct {
    enabled: bool = true,
    lock: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "true", .required = false, .doc = "Set false to store nothing." },
        .{ .key = "lock", .ty = "string", .default = "none", .required = false, .doc = "Lock file given to `eb-stack stack sbom --lock`. After a clean build the CycloneDX document is `sbom.cdx.json` beside `summary.json`. Required when enabled." },
    };
};

pub const Resume = struct {
    enabled: bool = false,
    easyconfigs: []const []const u8 = &.{},
    shards: u32 = 1,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to record the input identity and each successful line's module files, and to allow `run --resume-result`. With `--dry-run` and `--resume-result`, `run` prints a resume preview. False or absent, a run records neither and `--resume-result` is refused." },
        .{ .key = "easyconfigs", .ty = "array of string", .default = "[]", .required = false, .doc = "Easyconfig trees for `eb-stack stack order --easyconfigs` and, when `shards` is at least 2 and `[shards]` is not already planning, for `eb-stack stack shard --easyconfigs`. At least one is required when enabled, unless `[shards] easyconfigs` names one. `resume.easyconfigs` wins when it is not empty." },
        .{ .key = "shards", .ty = "integer", .default = "1", .required = false, .doc = "When `[shards]` is not planning, the `--shards` of `eb-stack stack shard` that makes the prelude and shard restart boundaries. Below 2, the list stays one unit." },
    };
};

pub const Attest = struct {
    enabled: bool = false,
    log_dir: ?[]const u8 = null,
    key: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    trusted: []const []const u8 = &.{},
    bin: []const u8 = "rfc9162-sidecar",
    image_digest_env: ?[]const u8 = null,
    easyconfigs: []const []const u8 = &.{},
    easyblocks: []const []const u8 = &.{},
    patches: []const []const u8 = &.{},

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to append an input record on `plan` and on `run`. False or absent, neither command records one, and `verify` is refused." },
        .{ .key = "log_dir", .ty = "string", .default = "none", .required = false, .doc = "Directory of the sidecar log. Required when enabled, and kept for this log alone: `rfc9162-sidecar sync` records every file in it." },
        .{ .key = "key", .ty = "string", .default = "none", .required = false, .doc = "PKCS#8 PEM file passed to `rfc9162-sidecar snapshot --key`. Required when enabled." },
        .{ .key = "origin", .ty = "string", .default = "none", .required = false, .doc = "Checkpoint origin passed to `rfc9162-sidecar snapshot --origin`. Required when enabled. A trusted line names this origin." },
        .{ .key = "trusted", .ty = "array of string", .default = "[]", .required = false, .doc = "Verifier lines `name+keyid+base64` passed to `rfc9162-sidecar verify-proof --trusted`. At least one is required when enabled." },
        .{ .key = "bin", .ty = "string", .default = "rfc9162-sidecar", .required = false, .doc = "The `rfc9162-sidecar` program. It is not probed with `--version`." },
        .{ .key = "image_digest_env", .ty = "string", .default = "none", .required = false, .doc = "Environment variable that holds the container image digest. When set, an empty value refuses the attestation." },
        .{ .key = "easyconfigs", .ty = "array of string", .default = "[]", .required = false, .doc = "Easyconfig trees for `eb-stack stack order --easyconfigs`. When empty, `resume.easyconfigs` is used, then `shards.easyconfigs`." },
        .{ .key = "easyblocks", .ty = "array of string", .default = "[]", .required = false, .doc = "Directories searched for the Python file that defines each resolved easyblock class. A class with no file is recorded with an empty path." },
        .{ .key = "patches", .ty = "array of string", .default = "[]", .required = false, .doc = "Extra directories searched, with the easyconfig's directory and the easyconfig trees, for a patch a resolved easyconfig names." },
    };
};

pub const Closure = struct {
    enabled: bool = false,
    format: []const u8 = "tar.zst",
    sign_key: ?[]const u8 = null,
    allowed_signers: ?[]const u8 = null,
    ledger_log: ?[]const u8 = null,
    ledger_key: ?[]const u8 = null,
    ledger_head: ?[]const u8 = null,
    ledger_pubkey: ?[]const u8 = null,
    stack: ?[]const u8 = null,
    actor: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to enable `eb-pipeline closure publish`." },
        .{ .key = "format", .ty = "string", .default = "tar.zst", .required = false, .doc = "Default archive format passed to `eb-local closure export`: `tar.zst`, `tar.gz`, or `tar`." },
        .{ .key = "sign_key", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to an OpenSSH Ed25519 private key passed to `eb-local closure export --sign`." },
        .{ .key = "allowed_signers", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to an OpenSSH allowed_signers file passed to `eb-local closure verify --allowed-signers`." },
        .{ .key = "ledger_log", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to the per-stack `eb-stack` JSON Lines ledger where `closure publish` records each closure." },
        .{ .key = "ledger_key", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to the Ed25519 PKCS#8 PEM key passed to `eb-stack ledger append --key`." },
        .{ .key = "ledger_head", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to the signed head JSON file updated by `eb-stack ledger append --head-out` and read by `eb-stack ledger prove --head`." },
        .{ .key = "ledger_pubkey", .ty = "string", .default = "none", .required = false, .doc = "Absolute path to the Ed25519 public key (PEM or 64 hex) passed to `eb-stack ledger prove --public-key` and `eb-local closure verify --ledger-pubkey`." },
        .{ .key = "stack", .ty = "string", .default = "none", .required = false, .doc = "Stack label recorded in the `eb-stack` ledger entry; defaults to `site.stack_generation` or `site.name`." },
        .{ .key = "actor", .ty = "string", .default = "none", .required = false, .doc = "Actor label recorded in the `eb-stack` ledger entry; defaults to `site.name`." },
    };
};

pub const Inventory = struct {
    enabled: bool = false,
    out_dir: ?[]const u8 = null,
    modules_dir: ?[]const u8 = null,
    key: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    shard: ?[]const u8 = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "enabled", .ty = "boolean", .default = "false", .required = false, .doc = "Set true to run `eb-where emit` after a clean build so login nodes can answer `eb-stack where`." },
        .{ .key = "out_dir", .ty = "string", .default = "none", .required = false, .doc = "Shared world-readable `noarch` directory where `<out_dir>/shards/<target>/<shard>.json` is written. Required when enabled." },
        .{ .key = "modules_dir", .ty = "string", .default = "none", .required = false, .doc = "Lmod `modules/all` directory to scan; defaults to `<filesystems.install_root>/modules/all`." },
        .{ .key = "key", .ty = "string", .default = "none", .required = false, .doc = "Optional Ed25519 private signing key (PKCS#8 PEM or 64-hex seed). Must not reside inside `out_dir`." },
        .{ .key = "scope", .ty = "string", .default = "none", .required = false, .doc = "Optional scope override (`arch` or `noarch`; defaults to `noarch` when target is `noarch` else `arch`)." },
        .{ .key = "shard", .ty = "string", .default = "none", .required = false, .doc = "Shard identifier written under `<out_dir>/shards/<target>/<shard>.json`; defaults to the run's build id or `full`." },
    };
};

pub const Site = struct {
    schema_version: u32,
    kind: []const u8,
    site: SiteInfo,
    scheduler: Scheduler,
    phase_defaults: ?PhaseArgs = null,
    targets: []const Target,
    filesystems: Filesystems,
    list: ?ListPolicy = null,
    admission: ?Admission = null,
    shards: ?Shards = null,
    resume_cfg: ?Resume = null,
    attest: ?Attest = null,
    sources: ?Sources = null,
    modules: Modules = .{},
    caches: ?Caches = null,
    checks: ?Checks = null,
    logs: ?Logs = null,
    rebuild: ?Rebuild = null,
    licences: ?Licences = null,
    easyblocks_pins: ?EasyblocksPins = null,
    environment: ?EnvironmentPolicy = null,
    notify: ?Notify = null,
    sbom: ?Sbom = null,
    watch: ?Watch = null,
    closure: ?Closure = null,
    build_wrappers: StringListMap = .{},
    install: ?Install = null,
    built_sources: []const BuiltSource = &.{},
    build_types: SiteBuildTypeMap = .{},
    inventory: ?Inventory = null,

    pub const fields = [_]FieldDoc{
        .{ .key = "schema_version", .ty = "integer", .default = "", .required = true, .doc = "Schema version; 1." },
        .{ .key = "kind", .ty = "string", .default = "", .required = true, .doc = "File kind; `site`." },
        .{ .key = "site", .ty = "table", .default = "", .required = true, .doc = "Site identity and tools." },
        .{ .key = "scheduler", .ty = "table", .default = "", .required = true, .doc = "Scheduler launch settings." },
        .{ .key = "phase_defaults", .ty = "table", .default = "none", .required = false, .doc = "Launch arguments per phase role." },
        .{ .key = "targets", .ty = "array of table", .default = "", .required = true, .doc = "Node types; at least one." },
        .{ .key = "filesystems", .ty = "table", .default = "", .required = true, .doc = "Paths." },
        .{ .key = "list", .ty = "table", .default = "none", .required = false, .doc = "What a build list line may carry; absent, a line is passed to `eb` as written." },
        .{ .key = "admission", .ty = "table", .default = "none", .required = false, .doc = "Inode admission." },
        .{ .key = "shards", .ty = "table", .default = "none", .required = false, .doc = "Shard planning." },
        .{ .key = "resume", .ty = "table", .default = "none", .required = false, .doc = "When enabled, `run` records the `eb-stack stack order --hashes-out` identity and can resume from it with `--resume-result`. With `--dry-run` and `--resume-result`, `run` prints a resume preview and writes the identity under a directory whose name ends in `-resume-preview`. Absent, a run does not record an identity." },
        .{ .key = "attest", .ty = "table", .default = "none", .required = false, .doc = "When enabled, `plan` and `run` append a hash of the exact inputs to an RFC 9162 sidecar log. Absent, they record nothing." },
        .{ .key = "sources", .ty = "table", .default = "none", .required = false, .doc = "Source prefetch." },
        .{ .key = "modules", .ty = "table", .default = "{}", .required = false, .doc = "Environment modules; absent, no module is loaded and no wrapper starts." },
        .{ .key = "caches", .ty = "table", .default = "none", .required = false, .doc = "Module caches." },
        .{ .key = "checks", .ty = "table", .default = "none", .required = false, .doc = "A test command run after a clean build and before caches." },
        .{ .key = "logs", .ty = "table", .default = "none", .required = false, .doc = "Log handling." },
        .{ .key = "rebuild", .ty = "table", .default = "none", .required = false, .doc = "Staged rebuild." },
        .{ .key = "licences", .ty = "table", .default = "none", .required = false, .doc = "Licence enforcement." },
        .{ .key = "easyblocks_pins", .ty = "table", .default = "none", .required = false, .doc = "Where `run` materializes `--include-easyblocks-from-commit` pins; without it such a line goes to EasyBuild as it stands." },
        .{ .key = "environment", .ty = "table", .default = "none", .required = false, .doc = "Variables of eb-pipeline's own environment that `run` refuses or drops before it starts anything; none without the table." },
        .{ .key = "notify", .ty = "table", .default = "none", .required = false, .doc = "Webhook POST of each run's summary; none without the table." },
        .{ .key = "sbom", .ty = "table", .default = "none", .required = false, .doc = "After a clean build, `eb-stack stack sbom --lock` writes `sbom.cdx.json` beside `summary.json`." },
        .{ .key = "watch", .ty = "table", .default = "none", .required = false, .doc = "Records what each install was built against in EESSI, for `watch`; none without the table." },
        .{ .key = "closure", .ty = "table", .default = "none", .required = false, .doc = "Signed relocatable closure publication and verification, for `closure publish` and `closure verify`; none without the table." },
        .{ .key = "build_wrappers", .ty = "table of arrays", .default = "{}", .required = false, .doc = "A command that runs one line's build in place of `eb`, by easyconfig file name: `\"X.eb\" = [\"bash\", \"wrap.sh\"]` builds X.eb as `bash wrap.sh eb X.eb ...`. Only the build: source fetches and probes run `eb` itself. Refused for a staged rebuild, which runs `eb` through eb-staged-rebuild." },
        .{ .key = "install", .ty = "table", .default = "none", .required = false, .doc = "The release binaries `install` puts in place, each pinned by its SHA-256; none without the table." },
        .{ .key = "built_sources", .ty = "array of table", .default = "[]", .required = false, .doc = "Source tarballs the recipe repository builds from its own tracked files, which `check --built-sources` rebuilds from `HEAD` and compares." },
        .{ .key = "build_types", .ty = "table of tables", .default = "{}", .required = false, .doc = "Values a build type changes over the whole file, `[build_types.NAME]`, applied when a command reads the file with `--build-type NAME`." },
        .{ .key = "inventory", .ty = "table", .default = "none", .required = false, .doc = "Signed per-shard module inventory emission after a clean build, for `eb-stack where`; none without the table." },
    };

    /// The `build_wrappers` command of the line building `easyconfig`, by its file name.
    pub fn buildWrapper(self: *const Site, easyconfig: []const u8) ?[]const []const u8 {
        if (easyconfig.len == 0 or std.mem.endsWith(u8, easyconfig, "/")) return null;
        const name = std.fs.path.basename(easyconfig);
        if (name.len == 0) return null;
        return self.build_wrappers.get(name);
    }

    /// `filesystems.install_root`, before a target's `site_prefix`.
    pub fn defaultInstallRoot(self: *const Site) []const u8 {
        return self.filesystems.install_root;
    }

    pub fn admissionOn(self: *const Site) ?*const Admission {
        if (self.admission) |*a| if (a.enabled) return a;
        return null;
    }

    pub fn shardsOn(self: *const Site) ?*const Shards {
        if (self.shards) |*s| if (s.enabled and s.count >= 2) return s;
        return null;
    }

    pub fn resumeOn(self: *const Site) ?*const Resume {
        if (self.resume_cfg) |*r| if (r.enabled) return r;
        return null;
    }

    pub fn attestOn(self: *const Site) ?*const Attest {
        if (self.attest) |*a| if (a.enabled) return a;
        return null;
    }

    pub fn sourcesOn(self: *const Site) ?*const Sources {
        if (self.sources) |*s| if (s.enabled and s.prefetch) return s;
        return null;
    }

    pub fn cachesOn(self: *const Site) ?*const Caches {
        if (self.caches) |*c| if (c.enabled) return c;
        return null;
    }

    pub fn checksOn(self: *const Site) ?*const Checks {
        if (self.checks) |*c| if (c.enabled) return c;
        return null;
    }

    pub fn logsOn(self: *const Site) ?*const Logs {
        if (self.logs) |*l| if (l.enabled) return l;
        return null;
    }

    pub fn rebuildOn(self: *const Site) ?*const Rebuild {
        if (self.rebuild) |*r| {
            if (!r.enabled) return null;
            if (r.staged) return r;
            for (self.targets) |t| {
                if (t.staged == true) return r;
            }
        }
        return null;
    }

    pub fn licencesOn(self: *const Site) ?*const Licences {
        if (self.licences) |*l| if (l.enabled and l.enforce) return l;
        return null;
    }

    pub fn eessiOn(self: *const Site) ?*const Eessi {
        if (self.modules.eessi) |*e| if (e.enabled) return e;
        return null;
    }

    pub fn notifyOn(self: *const Site) ?*const Notify {
        if (self.notify) |*n| if (n.enabled) return n;
        return null;
    }

    pub fn sbomOn(self: *const Site) ?*const Sbom {
        if (self.sbom) |*s| if (s.enabled) return s;
        return null;
    }

    pub fn closureOn(self: *const Site) ?*const Closure {
        if (self.closure) |*c| if (c.enabled) return c;
        return null;
    }

    pub fn watchOn(self: *const Site) ?*const Watch {
        if (self.watch) |*w| if (w.enabled) return w;
        return null;
    }

    pub fn inventoryOn(self: *const Site) ?*const Inventory {
        if (self.inventory) |*inv| if (inv.enabled) return inv;
        return null;
    }

    pub fn project(self: *const Site) []const u8 {
        return self.site.project orelse self.site.name;
    }

    pub fn findTarget(self: *const Site, name: []const u8) ?*const Target {
        for (self.targets) |*t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }

    pub fn targetOrErr(self: *const Site, gpa: Allocator, name: []const u8) Allocator.Error!union(enum) { ok: *const Target, err: []u8 } {
        if (self.findTarget(name)) |t| return .{ .ok = t };
        var known: std.ArrayList(u8) = .empty;
        defer known.deinit(gpa);
        for (self.targets, 0..) |t, idx| {
            if (idx > 0) try known.appendSlice(gpa, ", ");
            try known.appendSlice(gpa, t.name);
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "unknown target `{s}`; known: {s}", .{ name, known.items }) };
    }
};

pub const Section = struct {
    path: []const u8,
    fields: []const FieldDoc,
};

pub const sections = [_]Section{
    .{ .path = "", .fields = &Site.fields },
    .{ .path = "site", .fields = &SiteInfo.fields },
    .{ .path = "site.tools", .fields = &Tools.fields },
    .{ .path = "site.tools.<tool>", .fields = &ToolSpec.fields },
    .{ .path = "scheduler", .fields = &Scheduler.fields },
    .{ .path = "phase_defaults", .fields = &PhaseArgs.fields },
    .{ .path = "targets[]", .fields = &Target.fields },
    .{ .path = "targets[].phases", .fields = &PhaseArgs.fields },
    .{ .path = "targets[].route", .fields = &Route.fields },
    .{ .path = "targets[].select", .fields = &Select.fields },
    .{ .path = "targets[].hardware", .fields = &Hardware.fields },
    .{ .path = "targets[].cpu_hardware", .fields = &Hardware.fields },
    .{ .path = "targets[].build_types.<name>", .fields = &BuildTypeOverride.fields },
    .{ .path = "filesystems", .fields = &Filesystems.fields },
    .{ .path = "list", .fields = &ListPolicy.fields },
    .{ .path = "admission", .fields = &Admission.fields },
    .{ .path = "shards", .fields = &Shards.fields },
    .{ .path = "resume", .fields = &Resume.fields },
    .{ .path = "attest", .fields = &Attest.fields },
    .{ .path = "sources", .fields = &Sources.fields },
    .{ .path = "sources.cache", .fields = &SourceCache.fields },
    .{ .path = "sources.cache.files[]", .fields = &CacheFile.fields },
    .{ .path = "sources.assets[]", .fields = &OfflineAsset.fields },
    .{ .path = "sources.foreign[]", .fields = &ForeignInput.fields },
    .{ .path = "modules", .fields = &Modules.fields },
    .{ .path = "modules.eessi", .fields = &Eessi.fields },
    .{ .path = "modules.env[]", .fields = &ModuleEnv.fields },
    .{ .path = "caches", .fields = &Caches.fields },
    .{ .path = "caches.targets[]", .fields = &CacheTarget.fields },
    .{ .path = "checks", .fields = &Checks.fields },
    .{ .path = "logs", .fields = &Logs.fields },
    .{ .path = "logs.rotate", .fields = &Rotate.fields },
    .{ .path = "rebuild", .fields = &Rebuild.fields },
    .{ .path = "licences", .fields = &Licences.fields },
    .{ .path = "easyblocks_pins", .fields = &EasyblocksPins.fields },
    .{ .path = "licences.required", .fields = &LicenceRequired.fields },
    .{ .path = "environment", .fields = &EnvironmentPolicy.fields },
    .{ .path = "notify", .fields = &Notify.fields },
    .{ .path = "sbom", .fields = &Sbom.fields },
    .{ .path = "watch", .fields = &Watch.fields },
    .{ .path = "watch.abi_drift", .fields = &AbiDrift.fields },
    .{ .path = "closure", .fields = &Closure.fields },
    .{ .path = "install", .fields = &Install.fields },
    .{ .path = "install.tools[]", .fields = &InstallTool.fields },
    .{ .path = "build_types.<name>", .fields = &SiteBuildType.fields },
    .{ .path = "built_sources[]", .fields = &BuiltSource.fields },
    .{ .path = "inventory", .fields = &Inventory.fields },
};

/// Render the key reference as plain text (exact parity with `schema::reference`).
pub fn reference(gpa: Allocator) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "Site file reference (kind = \"site\", schema_version = 1)\n");
    try out.appendSlice(gpa, "Unknown keys are errors. Absent optional sections are skipped.\n");
    for (sections) |sec| {
        try out.print(gpa, "\n[{s}]\n", .{if (sec.path.len == 0) "top level" else sec.path});
        for (sec.fields) |f| {
            if (f.default.len == 0) {
                try out.print(gpa, "  {s} ({s}, {s})\n      {s}\n", .{
                    f.key,
                    f.ty,
                    if (f.required) "required" else "optional",
                    f.doc,
                });
            } else {
                try out.print(gpa, "  {s} ({s}, {s}, default: {s})\n      {s}\n", .{
                    f.key,
                    f.ty,
                    if (f.required) "required" else "optional",
                    f.default,
                    f.doc,
                });
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

test "reference covers all documented sections and fields" {
    const gpa = std.testing.allocator;
    const text = try reference(gpa);
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Site file reference (kind = \"site\", schema_version = 1)\n"));
    for (sections) |sec| {
        for (sec.fields) |f| {
            try std.testing.expect(f.doc.len > 0 and f.ty.len > 0);
            try std.testing.expect(std.mem.indexOf(u8, text, f.doc) != null);
        }
    }
}

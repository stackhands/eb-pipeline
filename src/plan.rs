//! Plan construction: phases, launch lines, environments, tool calls.
//!
//! The planner is pure. `run` executes the commands built here.

use crate::easystack::is_easystack;
use crate::exit::{self, Fail};
use crate::package_plan::{Input as PackagePlanInput, Verification, R_DESCRIPTION_CHECK};
use crate::resolve::{Role, Scope};
use crate::schema::ListPolicy;
use crate::tools::Tool;
use crate::util::{list_word, parse_list, quote, ListLine};
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

/// One subprocess the driver starts.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Cmd {
    /// What it is: `probe:<tool>`, `shard`, `fetch:<stem>`, `admit:<unit>`,
    /// `build:<stem>`, `keep-failed:<stem>`, `check`, `cache` or `rotate`.
    pub name: String,
    /// Full argument vector: launch prefix, module wrapper, tool.
    pub argv: Vec<String>,
    /// Environment added to the phase environment.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// What to know about it, such as what its exit codes mean.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

/// One phase of a plan.
#[derive(Debug, Clone, Serialize)]
pub struct PlanPhase {
    /// The phase, one of [`PHASES`].
    pub name: String,
    /// `planned` or `not configured`; `refused` for an admission that
    /// `admission.required` asks for and the site file cannot provide.
    pub status: String,
    /// Why the phase is not planned.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The [`Role`] its commands take their launch arguments from.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    /// The phase environment, which every command gets.
    pub env: BTreeMap<String, String>,
    /// The commands, in the order `run` starts them.
    pub commands: Vec<Cmd>,
}

/// The plan file `plan` writes: every phase of a run, with its commands.
#[derive(Debug, Clone, Serialize)]
pub struct Plan {
    /// Version of this format, 1.
    pub schema_version: u32,
    /// `plan`.
    pub kind: String,
    /// `site.name`.
    pub site: String,
    /// The target's name.
    pub target: String,
    /// The build type, `default` without one.
    pub build_type: String,
    /// The run id.
    pub run_id: String,
    /// The build list, as given.
    pub list: String,
    /// SHA-256 of the eb-stack `package.plan.json`, for a package-plan input.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_plan_digest: Option<String>,
    /// Where the run writes its logs.
    pub log_dir: String,
    /// The build list's lines, without blank lines and comments.
    pub lines: usize,
    /// Lines kept by the target's selector; absent without `[targets.select]`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected: Option<usize>,
    /// File the selected lines are written to, which `stack shard` reads.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_list: Option<String>,
    /// Every phase, in [`PHASES`] order, planned or not.
    pub phases: Vec<PlanPhase>,
    /// Lines left out by the target's selector.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub deselected: Vec<Deselected>,
    /// Checkpoint and inclusion proof of the input record, when `[attest]` is
    /// enabled. Absent, the plan JSON is unchanged.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_attestation: Option<crate::attest::InputAttestation>,
}

/// A line that the target's selector left out.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Deselected {
    /// The line's easyconfig.
    pub easyconfig: String,
    /// `all`: the selector reads the whole list, before `stack shard`.
    pub unit: String,
}

/// Every phase, in the order a run goes through them.
pub const PHASES: [&str; 11] = [
    "preflight",
    "licences",
    "shard",
    "sources",
    "admission",
    "build",
    "checks",
    "verification",
    "caches",
    "inventory",
    "logs",
];

/// The software tree of a staged rebuild whose trees come from the build
/// node, as the plan shows it; `exec rebuild --roots-from-env` puts the
/// node's tree in its place.
pub const NODE_SOFTWARE: &str = "<EASYBUILD_INSTALLPATH>/software";

/// The module tree counterpart of [`NODE_SOFTWARE`].
pub const NODE_MODULES: &str = "<EASYBUILD_INSTALLPATH>/modules";

/// Kind of a build unit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnitKind {
    /// Whole build list (unsharded).
    All,
    /// Lifted CPU-only prerequisites and CPU-only roots (`cpu-prerequisites.list`).
    CpuPrerequisites,
    /// Shared accelerator/build prelude (`prelude.list`).
    Prelude,
    /// One parallel shard (`shard-NN.list`).
    Shard,
}

impl UnitKind {
    /// Whether this unit is a prelude or `cpu-prerequisites` unit eligible for
    /// grouped wave allocations.
    pub fn is_prelude(self) -> bool {
        matches!(self, Self::CpuPrerequisites | Self::Prelude)
    }
}

/// A build unit: the whole list, or one shard list.
#[derive(Debug, Clone)]
pub struct Unit {
    /// `all`, `cpu-prerequisites`, `prelude`, or the shard's name.
    pub name: String,
    /// Typed unit classification.
    pub kind: UnitKind,
    /// [`Role::Cpu`] for the CPU prerequisites, else [`Role::Build`].
    pub role: Role,
    /// Its build list lines, in order.
    pub lines: Vec<ListLine>,
    /// Inode footprint from the shard plan.
    pub footprint: Option<u64>,
    /// The lines `eb` runs, one for each of `lines`, when `stack shard
    /// --materialize` wrote the unit's `.local.list`: a `--from-commit` line
    /// there names the commit's easyconfig in the shard directory and spells
    /// out `--robot-paths`, so the build needs no download. `lines` stays the
    /// line's identity, for logs, selection and resume.
    pub exec_lines: Option<Vec<ListLine>>,
    /// Verified dependency waves of zero-based indices into `lines`, from
    /// `stack shard`'s `plan.json`. Empty when `plan.json` omitted `waves` or
    /// the unit is not a prelude/CPU-prerequisites unit.
    pub waves: Vec<Vec<usize>>,
}

impl Unit {
    /// The line `eb` runs for `lines[i]`.
    pub fn exec_line(&self, i: usize) -> &ListLine {
        self.exec_lines.as_ref().map_or(&self.lines[i], |e| &e[i])
    }
}

/// One scheduler allocation inside a build unit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BuildBatch {
    /// Zero-based index of this batch within its unit.
    pub index: usize,
    /// Groups of zero-based indices into `unit.lines` separated by wave
    /// barriers. Lines inside one inner `Vec` are mutually independent when
    /// `verified_waves` is true.
    pub waves: Vec<Vec<usize>>,
    /// Whether `waves` came from verified dependency waves in `plan.json`
    /// (required before allowing intra-wave concurrency above 1).
    pub verified_waves: bool,
}

impl BuildBatch {
    /// All line indices in this batch, in wave order.
    pub fn line_indices(&self) -> Vec<usize> {
        self.waves.iter().flat_map(|w| w.iter().copied()).collect()
    }
}

/// A line's build command before scheduler and module wrapping.
struct LineInner {
    argv: Vec<String>,
    env: BTreeMap<String, String>,
    note: Option<String>,
}

/// Builds the commands of one target's run of a build list.
#[derive(Clone)]
pub struct Planner<'a> {
    /// Where the phases run.
    pub scope: Scope<'a>,
    /// The build list, as given.
    pub list_path: String,
    /// Scheduler job id read at run time; `None` plans the `${NAME}` placeholder.
    pub job_id: Option<String>,
    /// Value of the route's receipt digest variable read at run time.
    pub route_digest: Option<String>,
    /// Values of the `[shards]` `*_from_env` variables read at run
    /// time; `None` plans the `${NAME}` placeholders and keeps every
    /// installed-modules directory.
    pub runtime_env: Option<BTreeMap<String, String>>,
    /// Whether `--force` gave a line `-f`: the run then builds a copy of
    /// the list, which `stack shard` reads.
    pub forced: bool,
    /// Whether `run` replaced easyblocks pins of the list with their files.
    pub pinned: bool,
    /// Bundle directory requested by `--offline-bundle`.
    pub offline_bundle: Option<PathBuf>,
    /// Network-isolating command requested by `--require-offline`.
    pub offline_wrapper: Vec<String>,
    /// Validated eb-stack package-plan input, when one was selected.
    pub package_plan: Option<PackagePlanInput>,
    /// Whether to run the package plan's ecosystem-native checks.
    pub verify_package_plan: bool,
}

/// Module path of an easyconfig relative to `<modules_root>/all`, without extension.
pub fn module_rel(easyconfig: &str) -> Option<String> {
    let (name, _) = crate::util::package_of(easyconfig);
    let base = easyconfig.rsplit('/').next().unwrap_or(easyconfig);
    let stem = base.strip_suffix(".eb").unwrap_or(base);
    let version = stem.strip_prefix(&format!("{name}-"))?;
    Some(format!("{name}/{version}"))
}

/// Whether a build list line asks for a rebuild, by whole options only.
pub fn wants_rebuild(line: &ListLine) -> bool {
    line.args
        .iter()
        .any(|a| a == "--rebuild" || a == "-f" || a == "--force")
}

/// Why `policy` refuses `line`, naming the line and what it carries.
///
/// `allowed_options` is an allowlist of exact names. A word after the
/// easyconfig is an option, `NAME` or `NAME=VALUE`, and `NAME` has to be
/// listed as written: EasyBuild completes an unambiguous prefix such as
/// `--hook`, so a prefix is a different name here and is refused. A
/// one-letter option matches only bare, since `-x=VALUE` is not its value
/// form. A word that does not begin with `-` is refused: after an option
/// that takes no value EasyBuild reads it as another easyconfig, and which
/// options take a value is EasyBuild's knowledge, so a value is written
/// `NAME=VALUE`. `--` ends the options for EasyBuild and is refused too.
///
/// `easyconfig_trees` accepts a file name without a directory, or an absolute
/// path without `..` under one of the trees. The comparison is of the text:
/// no symbolic link is resolved.
pub fn line_refusal(policy: &ListPolicy, line: &ListLine) -> Option<String> {
    let refuse = |why: String| Some(format!("build list line `{}`: {why}", line.raw));
    if let Some(allowed) = &policy.allowed_options {
        if line.easyconfig.starts_with('-') {
            return refuse(format!(
                "the first word is the easyconfig, and `{}` is an option, which list.allowed_options refuses there",
                line.easyconfig
            ));
        }
        for word in &line.args {
            if !word.starts_with('-') {
                return refuse(format!(
                    "`{word}` follows the easyconfig and is not an option, which list.allowed_options refuses; write the value of an option as NAME=VALUE"
                ));
            }
            let name = if word.starts_with("--") {
                word.split_once('=').map_or(word.as_str(), |(name, _)| name)
            } else {
                word.as_str()
            };
            if name == "--" || !allowed.iter().any(|a| a == name) {
                return refuse(format!("option `{name}` is not in list.allowed_options"));
            }
        }
    }
    if let Some(trees) = &policy.easyconfig_trees {
        if !easyconfig_in_trees(trees, &line.easyconfig) {
            return refuse(format!(
                "easyconfig `{}` is neither a file name nor a path under list.easyconfig_trees",
                line.easyconfig
            ));
        }
    }
    None
}

/// Why `line`, as the build list has it, is refused by
/// `list.refuse_written`, or None. Run it on the list as read, before
/// `run --force` adds its `-f`.
pub fn written_refusal(policy: &ListPolicy, line: &ListLine) -> Option<String> {
    let name = line.args.iter().find_map(|word| {
        let name = if word.starts_with("--") {
            word.split_once('=').map_or(word.as_str(), |(name, _)| name)
        } else {
            word.as_str()
        };
        policy
            .refuse_written
            .iter()
            .any(|r| r == name)
            .then_some(name)
    })?;
    Some(format!(
        "build list line `{}`: `{name}` is written in the list, which list.refuse_written refuses; `run --force` forces a line for one run, so take the flag out of the list",
        line.raw
    ))
}

/// Whether `easyconfig` is a file name without a directory, or an absolute
/// path without `..` under one of `trees`, by its text.
fn easyconfig_in_trees(trees: &[String], easyconfig: &str) -> bool {
    if easyconfig.contains('\0') {
        return false;
    }
    if !easyconfig.contains('/') {
        return !matches!(easyconfig, "" | "." | "..") && !easyconfig.starts_with('-');
    }
    let path = Path::new(easyconfig);
    path.is_absolute()
        && !path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        && trees.iter().any(|tree| path.starts_with(Path::new(tree)))
}

/// Append EasyBuild's options and one easyconfig operand. A leading-dash
/// operand follows `--`; ordinary lines retain their historical order.
/// `options` with every `--hooks=F` and `--hooks F` replaced by one
/// `--hooks=CHAIN`, and the last `F` (if any) returned.
fn chain_hooks(options: Vec<String>, chain: &str) -> (Vec<String>, Option<String>) {
    let mut out = Vec::with_capacity(options.len() + 1);
    let mut site = None;
    let mut it = options.into_iter();
    while let Some(o) = it.next() {
        if let Some(f) = o.strip_prefix("--hooks=") {
            site = Some(f.to_string());
        } else if o == "--hooks" {
            if let Some(f) = it.next() {
                site = Some(f);
            }
        } else {
            out.push(o);
        }
    }
    out.push(format!("--hooks={chain}"));
    (out, site)
}

fn push_eb_line(argv: &mut Vec<String>, easyconfig: &str, options: Vec<String>) {
    if easyconfig.starts_with('-') {
        argv.extend(options);
        argv.push("--".into());
        argv.push(easyconfig.into());
    } else {
        argv.push(easyconfig.into());
        argv.extend(options);
    }
}

/// Line options for a fetch with the robot disabled: a bare `--robot` goes,
/// and the last `--robot P` or `--robot=P` path stays at the front of the
/// search path so the line's easyconfig is still found. EasyBuild searches `P` then
/// `--robot-paths`, which `--robot-paths=P:X` keeps; `P:` is `P` followed by
/// the default paths.
pub fn without_robot<'a>(args: impl Iterator<Item = &'a String>) -> Vec<String> {
    let mut robot: Option<&str> = None;
    let mut out: Vec<String> = Vec::new();
    let mut args = args.peekable();
    while let Some(a) = args.next() {
        if a == "--robot" {
            robot = match args.peek() {
                Some(path) if !path.starts_with('-') => {
                    Some(args.next().expect("peeked at the path").as_str())
                }
                _ => Some(""),
            };
        } else if let Some(p) = a.strip_prefix("--robot=") {
            robot = Some(p);
        } else {
            out.push(a.clone());
        }
    }
    let Some(lead) = robot.filter(|p| !p.is_empty()) else {
        return out;
    };
    match out.iter().rposition(|a| a.starts_with("--robot-paths=")) {
        Some(i) => out[i] = format!("--robot-paths={lead}:{}", &out[i]["--robot-paths=".len()..]),
        None => out.push(format!("--robot-paths={lead}:")),
    }
    out
}

/// The easyconfigs `eb --missing-modules` lists, in its order: the file
/// name in parentheses at the end of each `* MODULE (FILE.eb)` line.
pub fn missing_recipes(output: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for line in output.lines() {
        let Some(rest) = line.trim().strip_prefix("* ") else {
            continue;
        };
        let Some(inner) = rest.strip_suffix(')') else {
            continue;
        };
        let Some(open) = inner.rfind('(') else {
            continue;
        };
        let file = &inner[open + 1..];
        if file.ends_with(".eb")
            && !file.contains(char::is_whitespace)
            && !out.iter().any(|f| f == file)
        {
            out.push(file.to_string());
        }
    }
    out
}

/// Whether a line rebuilds what is installed: `--rebuild`, `--force` or
/// `-f`. Its own easyconfig is fetched even when its module is there.
pub fn line_forces(line: &ListLine) -> bool {
    line.args
        .iter()
        .any(|a| a.starts_with("--rebuild") || a == "--force" || a == "-f")
}

/// A scheduler job id: digits only, positive, no leading zero.
pub fn valid_job_id(s: &str) -> bool {
    !s.is_empty() && !s.starts_with('0') && s.chars().all(|c| c.is_ascii_digit())
}

fn stem(easyconfig: &str) -> String {
    let base = easyconfig.rsplit('/').next().unwrap_or(easyconfig);
    base.strip_suffix(".eb").unwrap_or(base).to_string()
}

/// Hands out log stems that stay unique across a whole run.
#[derive(Default)]
pub struct StemSeq(BTreeMap<String, usize>);

impl StemSeq {
    /// The log stem of the next line with `easyconfig`: its file name without
    /// `.eb`, then `.2`, `.3` and so on for later lines with the same name.
    pub fn next(&mut self, easyconfig: &str) -> String {
        let s = stem(easyconfig);
        let n = self.0.entry(s.clone()).or_insert(0);
        *n += 1;
        if *n == 1 {
            s
        } else {
            format!("{s}.{n}")
        }
    }
}

/// Log stems, unique across the lines.
pub fn unique_stems(lines: &[ListLine]) -> Vec<String> {
    let mut seq = StemSeq::default();
    lines.iter().map(|l| seq.next(&l.easyconfig)).collect()
}

impl<'a> Planner<'a> {
    /// A planner without run-time values, which plans placeholders for them.
    pub fn new(scope: Scope<'a>, list_path: String) -> Self {
        Planner {
            scope,
            list_path,
            job_id: None,
            route_digest: None,
            runtime_env: None,
            forced: false,
            pinned: false,
            offline_bundle: None,
            offline_wrapper: Vec::new(),
            package_plan: None,
            verify_package_plan: false,
        }
    }

    /// Apply the target's selector to the list lines, in order. Kept lines
    /// carry the arguments `strip` leaves; the others are recorded. Without a
    /// selector every line is kept as read and nothing is recorded. A stripped
    /// line that cannot be written as one build list line is an error.
    pub fn select_lines(
        &self,
        lines: &[ListLine],
    ) -> Result<(Vec<ListLine>, Vec<Deselected>), Fail> {
        let Some(sel) = &self.scope.target.select else {
            return Ok((lines.to_vec(), Vec::new()));
        };
        let mut kept = Vec::new();
        let mut out = Vec::new();
        for l in lines {
            let r = crate::select::select_line(sel, l)?;
            if r.planned {
                let raw = if sel.strip {
                    let mut words = Vec::new();
                    for a in std::iter::once(&l.easyconfig).chain(&r.args) {
                        words.push(list_word(a)?);
                    }
                    words.join(" ")
                } else {
                    l.raw.clone()
                };
                kept.push(ListLine {
                    raw,
                    args: r.args,
                    ..l.clone()
                });
            } else {
                out.push(Deselected {
                    easyconfig: l.easyconfig.clone(),
                    unit: "all".into(),
                });
            }
        }
        Ok((kept, out))
    }

    /// Where the selected build list lives, when the target has a selector.
    pub fn selected_list_path(&self) -> Option<PathBuf> {
        self.scope.target.select.as_ref()?;
        Some(
            PathBuf::from(self.scope.log_dir())
                .join(format!("selected-{}.list", self.scope.target.name)),
        )
    }

    /// Where a run writes generated build-list lines, which `stack shard`
    /// reads: package-plan recipes, lines read from an easystack, or the
    /// lines of a list that `--force` changed. With a
    /// selector, the selected list holds them instead.
    pub fn easystack_list_path(&self) -> Option<PathBuf> {
        if self.scope.target.select.is_some() {
            return None;
        }
        let stem = if self.package_plan.is_some() {
            "package-plan"
        } else if is_easystack(Path::new(&self.list_path)) {
            "easystack"
        } else if self.forced {
            "forced"
        } else if self.pinned {
            "pinned"
        } else {
            return None;
        };
        Some(
            PathBuf::from(self.scope.log_dir())
                .join(format!("{stem}-{}.list", self.scope.target.name)),
        )
    }

    /// The list `stack shard` reads: the selected list when there is one,
    /// else the lines read from an easystack, else the list as given.
    fn shard_list(&self) -> String {
        match self
            .selected_list_path()
            .or_else(|| self.easystack_list_path())
        {
            Some(p) => p.display().to_string(),
            None => self.list_path.clone(),
        }
    }

    fn site(&self) -> &crate::schema::Site {
        self.scope.site
    }

    fn wrapped(
        &self,
        role: Role,
        phase: &str,
        inner: Vec<String>,
        modules: bool,
    ) -> Result<Vec<String>, Fail> {
        self.wrapped_routed(
            role,
            phase,
            inner,
            modules,
            (role == Role::Cpu).then_some(phase),
        )
    }

    fn wrapped_routed(
        &self,
        role: Role,
        phase: &str,
        inner: Vec<String>,
        modules: bool,
        route_phase: Option<&str>,
    ) -> Result<Vec<String>, Fail> {
        self.wrapped_routed_with(role, phase, None, inner, modules, route_phase)
    }

    /// `wrapped_routed` with launch arguments that replace the role's.
    fn wrapped_routed_with(
        &self,
        role: Role,
        phase: &str,
        args: Option<&str>,
        inner: Vec<String>,
        modules: bool,
        route_phase: Option<&str>,
    ) -> Result<Vec<String>, Fail> {
        let mut v = self.scope.launch_routed(role, phase, args, route_phase)?;
        if modules {
            v.extend(self.scope.module_wrap());
        }
        v.extend(self.offline_inner(phase, inner));
        Ok(v)
    }

    fn offline_inner(&self, phase: &str, inner: Vec<String>) -> Vec<String> {
        if self.offline_wrapper.is_empty()
            || !matches!(
                phase,
                "admission" | "build" | "checks" | "caches" | "logs" | "licences"
            )
        {
            return inner;
        }
        let mut out = self.offline_wrapper.clone();
        out.extend(inner);
        out
    }

    /// `<shard_dir>/<run-id>`, where `stack shard` writes its plan;
    /// `filesystems.shard_dir` defaults to `<scratch>/shards`.
    pub fn shard_dir(&self) -> String {
        let base = self
            .site()
            .filesystems
            .shard_dir
            .clone()
            .unwrap_or_else(|| format!("{}/shards", self.site().filesystems.scratch));
        format!("{}/{}", base.trim_end_matches('/'), self.scope.run_id)
    }

    /// Module trees of `stack shard --installed-modules-dir`: the configured
    /// ones, then those of `installed_modules_dirs_from_env`.
    fn installed_modules_dirs(&self) -> Vec<String> {
        let s = self.site().shards_on().expect("shards active");
        self.with_env_values(
            s.installed_modules_dirs.clone(),
            &s.installed_modules_dirs_from_env,
        )
    }

    /// `base`, then the colon-separated values of the variables `names`, read
    /// at run time; `${NAME}` in their place when planning.
    fn with_env_values(&self, mut v: Vec<String>, names: &[String]) -> Vec<String> {
        for n in names {
            match &self.runtime_env {
                None => v.push(format!("${{{n}}}")),
                Some(vars) => v.extend(
                    vars.get(n)
                        .map(String::as_str)
                        .unwrap_or("")
                        .split(':')
                        .filter(|d| !d.is_empty())
                        .map(str::to_string),
                ),
            }
        }
        v
    }

    /// Module trees `run` leaves out of the shard phase because they do not
    /// exist. A site's tree appears with its first install, and eb-stack
    /// refuses a directory that is missing.
    pub fn missing_installed_modules_dirs(&self) -> Vec<String> {
        if self.runtime_env.is_none() {
            return Vec::new();
        }
        self.installed_modules_dirs()
            .into_iter()
            .filter(|d| {
                std::fs::metadata(d).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
            })
            .collect()
    }

    /// The `stack shard` command of the shard phase, for a site with
    /// `[shards]` active.
    pub fn shard_cmd(&self) -> Result<Cmd, Fail> {
        let s = self.site().shards_on().expect("shards active");
        // The trees and robot paths of the shard phase's own environment
        // are read there, by `exec shard-paths`, which appends them.
        let mut a = Vec::new();
        if let (Some(url), Some(repo)) = (&s.easyconfigs_url, &s.easyconfigs_repo) {
            a.extend([
                crate::util::self_exe(),
                "exec".into(),
                "commit-pins".into(),
                format!("--git={}", s.git.clone().unwrap_or_default()),
                format!("--repo={repo}"),
                format!("--url={url}"),
            ]);
            for f in &s.easyconfigs_fallback_urls {
                a.push(format!("--fallback-url={f}"));
            }
            a.push(format!("--branch={}", s.easyconfigs_branch));
            a.push(format!("--list={}", self.shard_list()));
            a.push("--".into());
        }
        if !s.planning_module_dirs.is_empty()
            || !s.planning_modulepath_match.is_empty()
            || s.planning_robot_paths
        {
            a.extend([crate::util::self_exe(), "exec".into(), "shard-paths".into()]);
            for g in &s.planning_modulepath_match {
                a.push(format!("--modulepath-match={g}"));
            }
            for d in &s.planning_module_dirs {
                a.push(format!("--module-dir={d}"));
            }
            if s.planning_robot_paths {
                a.push("--robot-paths".into());
                if s.easyconfigs_repo.is_some() {
                    a.push("--build-robot-paths".into());
                }
            }
            a.push("--".into());
        }
        a.extend([
            Tool::EbStack.bin(self.site()),
            "stack".into(),
            "shard".into(),
            "--build-list".into(),
            self.shard_list(),
            "--shards".into(),
            s.count.to_string(),
            "--out-dir".into(),
            self.shard_dir(),
        ]);
        for e in self.with_env_values(s.easyconfigs.clone(), &s.easyconfigs_from_env) {
            a.push("--easyconfigs".into());
            a.push(e);
        }
        if let Some(repo) = &s.easyconfigs_repo {
            a.push("--easyconfigs-repo".into());
            a.push(repo.clone());
            a.push("--materialize".into());
            for p in self.with_env_values(Vec::new(), &s.build_robot_paths_from_env) {
                a.push("--build-robot-path".into());
                a.push(p);
            }
        }
        let missing = self.missing_installed_modules_dirs();
        for d in self.installed_modules_dirs() {
            if !missing.contains(&d) {
                a.push("--installed-modules-dir".into());
                a.push(d);
            }
        }
        if let Some(w) = &s.weights {
            a.push("--weights".into());
            a.push(w.clone());
        }
        if s.lift_cpu_prerequisites {
            a.push("--lift-cpu-prerequisites".into());
        }
        if let Some(adm) = self.site().admission_on() {
            if let Some(q) = adm.quota_total {
                a.push("--inode-quota".into());
                a.push(q.to_string());
                if let Some(m) = adm.margin {
                    a.push("--inode-margin".into());
                    a.push(m.to_string());
                }
            }
            if let Some(f) = &adm.footprints {
                a.push("--inode-footprints".into());
                a.push(f.clone());
            }
            if let Some(o) = adm.line_overhead {
                a.push("--inode-line-overhead".into());
                a.push(o.to_string());
            }
        }
        Ok(Cmd {
            name: "shard".into(),
            argv: self.wrapped(Role::Plan, "shard", a, true)?,
            env: BTreeMap::new(),
            note: Some(format!(
                "exit {} means the plan was built unsharded and the list builds as one unit",
                s.planner_exit_unsharded
            )),
        })
    }

    /// `stack order --hashes-out` for the lines a resume compares.
    ///
    /// The digest is the hash file `eb-stack` writes. This command does not
    /// hash easyconfigs itself.
    pub fn order_cmd(&self, lines: &[ListLine]) -> Result<Cmd, Fail> {
        let trees = crate::resume::easyconfig_trees(self.site());
        if trees.is_empty() {
            return Err(Fail::usage(
                "[resume] needs easyconfigs, on resume.easyconfigs or shards.easyconfigs",
            ));
        }
        let roots = crate::resume::roots(lines);
        if roots.is_empty() {
            return Err(Fail::usage(
                "[resume] found no package name to pass to stack order --root",
            ));
        }
        let dir = self.scope.log_dir();
        let mut a = vec![
            Tool::EbStack.bin(self.site()),
            "stack".into(),
            "order".into(),
            "--out".into(),
            crate::resume::order_path(&dir).display().to_string(),
            "--hashes-out".into(),
            crate::resume::hashes_path(&dir).display().to_string(),
        ];
        for tree in trees {
            a.push("--easyconfigs".into());
            a.push(tree);
        }
        for root in roots {
            a.push("--root".into());
            a.push(root);
        }
        Ok(Cmd {
            name: "order".into(),
            argv: self.wrapped(Role::Plan, "shard", a, true)?,
            env: BTreeMap::new(),
            note: Some(
                "input identity from stack order --hashes-out; a mismatch refuses --resume-result"
                    .into(),
            ),
        })
    }

    /// `stack shard` for restart boundaries when `[shards]` is not planning.
    pub fn boundary_shard_cmd(&self) -> Result<Cmd, Fail> {
        let r = self.site().resume_on().expect("resume active");
        let trees = crate::resume::easyconfig_trees(self.site());
        let mut a = vec![
            Tool::EbStack.bin(self.site()),
            "stack".into(),
            "shard".into(),
            "--build-list".into(),
            self.shard_list(),
            "--shards".into(),
            r.shards.to_string(),
            "--out-dir".into(),
            self.shard_dir(),
        ];
        for tree in trees {
            a.push("--easyconfigs".into());
            a.push(tree);
        }
        Ok(Cmd {
            name: "shard".into(),
            argv: self.wrapped(Role::Plan, "shard", a, true)?,
            env: BTreeMap::new(),
            note: Some(
                "restart boundaries; a successful unit whose outputs remain is skipped on --resume-result"
                    .into(),
            ),
        })
    }

    /// Module files of `line` that exist now, under the target's modules root.
    pub fn declared_outputs(&self, line: &ListLine) -> Vec<String> {
        let Some(rel) = module_rel(&line.easyconfig) else {
            return Vec::new();
        };
        let root = self.scope.modules_root();
        let base = format!("{}/all/{rel}", root.trim_end_matches('/'));
        [format!("{base}.lua"), base]
            .into_iter()
            .filter(|p| Path::new(p).is_file())
            .collect()
    }

    /// A command eb-pipeline runs for `phase` as it runs `stack shard`: with
    /// the plan role's launch, inside the module wrapper.
    pub fn plan_role_cmd(&self, phase: &str, inner: Vec<String>) -> Result<Cmd, Fail> {
        Ok(Cmd {
            name: phase.into(),
            argv: self.wrapped(Role::Plan, phase, inner, true)?,
            env: BTreeMap::new(),
            note: None,
        })
    }

    /// Route phase of a command of `role`; only CPU-role units are routed.
    fn route_phase(role: Role, phase: &'static str) -> Option<&'static str> {
        (role == Role::Cpu).then_some(phase)
    }

    /// Environment of a routed command of `role` in `phase`.
    fn route_env(&self, role: Role, phase: &'static str) -> BTreeMap<String, String> {
        match Self::route_phase(role, phase) {
            Some(p) => self.scope.route_env(p, self.route_digest.as_deref()),
            None => BTreeMap::new(),
        }
    }

    /// The `eb --fetch` command of `line`, logged as `name`, in a unit of
    /// `unit_role`; the fetch of a CPU-role unit goes through its route.
    pub fn prefetch_cmd(&self, line: &ListLine, name: &str, unit_role: Role) -> Result<Cmd, Fail> {
        self.check_line(line)?;
        let mut options = vec!["--fetch".into()];
        options.extend(self.robot_options(line));
        options.extend(self.source_extra_args());
        self.source_step(
            line,
            format!("fetch:{name}"),
            unit_role,
            std::slice::from_ref(&line.easyconfig),
            options,
        )
    }

    /// `eb LINE --robot --missing-modules` with the options of the
    /// prefetch: the modules of the line's closure that are not installed,
    /// which `run` fetches. `--fetch` takes no account of installed modules,
    /// and a fetch with `--robot` downloads the sources of every dependency,
    /// installed ones included.
    pub fn probe_cmd(&self, line: &ListLine, name: &str, unit_role: Role) -> Result<Cmd, Fail> {
        self.check_line(line)?;
        let mut options = self.robot_options(line);
        options.extend(self.source_extra_args());
        options.push("--missing-modules".into());
        self.source_step(
            line,
            format!("probe:{name}"),
            unit_role,
            std::slice::from_ref(&line.easyconfig),
            options,
        )
    }

    /// `eb RECIPES --fetch` with the line's options and the robot off, so
    /// that only `recipes`, the missing modules `probe_cmd` named, are
    /// fetched. The line's `--robot` paths stay on the search path.
    pub fn fetch_missing_cmd(
        &self,
        line: &ListLine,
        name: &str,
        unit_role: Role,
        recipes: &[String],
    ) -> Result<Cmd, Fail> {
        self.check_line(line)?;
        let args = line
            .args
            .iter()
            .filter(|x| !x.starts_with("--rebuild") && *x != "-r");
        let mut options = vec!["--fetch".into()];
        options.extend(without_robot(args));
        options.extend(
            self.source_extra_args()
                .into_iter()
                .filter(|x| x != "--disable-robot"),
        );
        self.source_step(line, format!("fetch:{name}"), unit_role, recipes, options)
    }

    /// The line's options for a sources step, with `--robot` unless
    /// `sources.extra_args` has `--disable-robot`.
    fn robot_options(&self, line: &ListLine) -> Vec<String> {
        let args = line.args.iter().filter(|x| !x.starts_with("--rebuild"));
        if self
            .source_extra_args()
            .iter()
            .any(|x| x == "--disable-robot")
        {
            without_robot(args)
        } else {
            let mut options = vec!["--robot".to_string()];
            options.extend(args.cloned());
            options
        }
    }

    fn source_extra_args(&self) -> Vec<String> {
        self.site()
            .sources_on()
            .map(|s| s.extra_args.clone())
            .unwrap_or_default()
    }

    /// The `eb` command of a sources step of `line`: `recipes` with `options`
    /// and the site's hooks, launched with `sources.alloc` or the short role.
    fn source_step(
        &self,
        line: &ListLine,
        name: String,
        unit_role: Role,
        recipes: &[String],
        options: Vec<String>,
    ) -> Result<Cmd, Fail> {
        let alloc = self.site().sources_on().and_then(|s| s.alloc.clone());
        let mut env = self.scope.line_env(&line.easyconfig);
        let options = self.with_hooks_chain(options, &mut env);
        let mut a = vec!["eb".to_string()];
        if recipes.iter().any(|r| r.starts_with('-')) {
            a.extend(options);
            a.push("--".into());
            a.extend(recipes.iter().cloned());
        } else {
            a.extend(recipes.iter().cloned());
            a.extend(options);
        }
        env.extend(self.scope.fetch_env());
        env.extend(self.scope.hardware_env(unit_role));
        env.extend(self.route_env(unit_role, "sources"));
        Ok(Cmd {
            name,
            argv: self.wrapped_routed_with(
                Role::Short,
                "sources",
                alloc.as_deref(),
                a,
                true,
                Self::route_phase(unit_role, "sources"),
            )?,
            env,
            note: None,
        })
    }

    fn source_easyconfigs(&self) -> Vec<String> {
        let sources = self.site().sources_on().expect("sources active");
        if !sources.easyconfigs.is_empty() {
            sources.easyconfigs.clone()
        } else {
            self.site()
                .shards
                .as_ref()
                .map(|s| s.easyconfigs.clone())
                .unwrap_or_default()
        }
    }

    /// The required eb-stack planner calls for an offline bundle.
    pub fn offline_planner_cmds(&self, lines: &[ListLine]) -> Result<Vec<Cmd>, Fail> {
        let Some(bundle) = &self.offline_bundle else {
            return Ok(Vec::new());
        };
        let planner = bundle.join("planner");
        let easystack = planner.join("easystack.yml");
        let trees = self.source_easyconfigs();
        let mut commands = Vec::new();
        if !lines.is_empty() {
            let mut order = vec![
                Tool::EbStack.bin(self.site()),
                "stack".into(),
                "order".into(),
            ];
            for tree in &trees {
                order.extend(["--easyconfigs".into(), tree.clone()]);
            }
            let roots: std::collections::BTreeSet<String> = lines
                .iter()
                .map(|line| {
                    let (name, version) = crate::util::package_of(&line.easyconfig);
                    version.map_or_else(|| name.clone(), |version| format!("{name}=={version}"))
                })
                .collect();
            for root in roots {
                order.extend(["--root".into(), root]);
            }
            order.extend([
                "--out".into(),
                planner.join("build-order.txt").display().to_string(),
                "--easystack-out".into(),
                easystack.display().to_string(),
            ]);
            commands.push(self.plan_role_cmd("offline-order", order)?);

            let mut files = vec![
                Tool::EbStack.bin(self.site()),
                "stack".into(),
                "files".into(),
                "--easystack".into(),
                easystack.display().to_string(),
            ];
            for tree in &trees {
                files.extend(["--easyconfigs".into(), tree.clone()]);
            }
            for path in self.scope.source_paths() {
                files.extend(["--sourcepath".into(), path]);
            }
            commands.push(self.plan_role_cmd("offline-files", files)?);
        }

        let sources = self.site().sources_on().expect("sources active");
        for (i, foreign) in sources.foreign.iter().enumerate() {
            let inspect = vec![
                Tool::EbStack.bin(self.site()),
                "package".into(),
                "inspect".into(),
                "--source".into(),
                foreign.source.clone(),
                "--format".into(),
                foreign.format.clone(),
                "--toolchain".into(),
                foreign.toolchain.clone(),
                "--out-dir".into(),
                planner
                    .join(format!("foreign-{:02}", i + 1))
                    .display()
                    .to_string(),
            ];
            commands.push(self.plan_role_cmd("offline-package-inspect", inspect)?);
        }
        Ok(commands)
    }

    /// The `stack admit` command of `unit`, with its inode `footprint`, for a
    /// site with `[admission]` active.
    pub fn admission_cmd(&self, unit: &str, footprint: u64) -> Result<Cmd, Fail> {
        let adm = self.site().admission_on().expect("admission active");
        let job = self
            .job_id
            .clone()
            .unwrap_or_else(|| format!("${{{}}}", adm.job_id_env));
        let mut a = vec![
            Tool::EbStack.bin(self.site()),
            "stack".into(),
            "admit".into(),
            "--reservations".into(),
            adm.reservations.clone().unwrap_or_default(),
            "--footprint".into(),
            footprint.to_string(),
            "--job".into(),
            job,
            "--lock-kind".into(),
            adm.lock_kind.clone(),
        ];
        if let Some(l) = &adm.lock {
            a.push("--lock".into());
            a.push(l.clone());
        }
        if let Some(m) = adm.margin {
            a.push("--margin".into());
            a.push(m.to_string());
        }
        if let Some(u) = adm.unknown_reserve {
            a.push("--unknown-reserve".into());
            a.push(u.to_string());
        }
        match (&adm.quota_gpfs, &adm.quota_json) {
            (Some(fs), _) => {
                a.push("--quota-gpfs".into());
                a.push(fs.clone());
                a.push("--quota-user".into());
                a.push(adm.quota_user.clone().unwrap_or_default());
                a.push("--mmlsquota".into());
                a.push(adm.mmlsquota.clone().unwrap_or_default());
            }
            (None, Some(j)) => {
                a.push("--quota-json".into());
                a.push(j.clone());
            }
            (None, None) => {}
        }
        if let Some(u) = &adm.live_jobs_user {
            a.push("--live-jobs-user".into());
            a.push(u.clone());
            for p in &adm.live_jobs_skip {
                a.push("--live-jobs-skip".into());
                a.push(p.clone());
            }
            a.push("--squeue".into());
            a.push(self.site().scheduler.squeue.clone().unwrap_or_default());
        }
        Ok(Cmd {
            name: format!("admit:{unit}"),
            argv: self.wrapped(Role::Short, "admission", a, false)?,
            env: BTreeMap::new(),
            note: Some(format!(
                "exit 78 retries up to {} attempts, waiting {}s doubling to at most {}s",
                adm.attempts, adm.wait_seconds, adm.max_wait_seconds
            )),
        })
    }

    /// Whether the target routes rebuilds through staged rebuild.
    pub fn staged_enabled(&self) -> bool {
        match self.site().rebuild_on() {
            Some(r) => self.scope.target.staged.unwrap_or(r.staged),
            None => false,
        }
    }

    /// Refuse `line` with exit 78 when `[list]` does not accept what it
    /// carries; without the table every line passes.
    pub fn check_line(&self, line: &ListLine) -> Result<(), Fail> {
        match self
            .site()
            .list
            .as_ref()
            .and_then(|policy| line_refusal(policy, line))
        {
            Some(why) => Err(Fail::new(exit::REFUSED, why)),
            None => Ok(()),
        }
    }

    /// Whether the line's module file exists under the target's modules root.
    pub fn installed(&self, line: &ListLine) -> bool {
        let Some(rel) = module_rel(&line.easyconfig) else {
            return false;
        };
        let base = format!("{}/all/{}", self.scope.modules_root(), rel);
        std::path::Path::new(&format!("{base}.lua")).is_file()
            || std::path::Path::new(&base).is_file()
    }

    /// Why a line whose command exited 0 is not built: `list.require_module`
    /// is set and the module file [`Planner::installed`] looks for is not
    /// there. An easyconfig whose file name gives no `Name/version` has no
    /// such file, and is not built either.
    pub fn missing_module(&self, line: &ListLine) -> Option<String> {
        let required = self.site().list.as_ref().is_some_and(|l| l.require_module);
        if !required || self.installed(line) {
            return None;
        }
        let rel = module_rel(&line.easyconfig).unwrap_or_else(|| "<Name>/<version>".into());
        Some(format!(
            "exited 0 and left no module file {}/all/{rel}[.lua], which list.require_module asks for",
            self.scope.modules_root()
        ))
    }

    /// Whether the build of `line` may be a staged rebuild: staged rebuild
    /// is enabled for the target, the line carries a whole rebuild option and
    /// its file name gives a `Name/version`. Whether the module is installed
    /// is decided on the node that builds the line, by `eb-pipeline exec rebuild` ([`crate::exec::rebuild`]):
    /// a modules root under a node-local link names another tree on the
    /// node that runs eb-pipeline.
    pub fn is_staged(&self, line: &ListLine) -> bool {
        self.staged_enabled() && wants_rebuild(line) && module_rel(&line.easyconfig).is_some()
    }

    /// Whether a staged rebuild takes its trees from the node that builds
    /// the line: with `modules.eessi.site_install`, EESSI-extend sets
    /// EasyBuild's install path when it loads, for that line's CPU and
    /// accelerator, so no path the site file names is the one EasyBuild
    /// writes. `exec rebuild --roots-from-env` reads it there.
    pub fn staged_roots_from_node(&self) -> bool {
        self.site().eessi_on().is_some_and(|e| e.site_install)
    }

    /// The software tree of a staged rebuild: the target's software root, or
    /// [`NODE_SOFTWARE`] when [`Planner::staged_roots_from_node`].
    fn staged_software_root(&self) -> String {
        if self.staged_roots_from_node() {
            NODE_SOFTWARE.into()
        } else {
            self.scope.software_root()
        }
    }

    /// The module tree of a staged rebuild: the target's modules root, or
    /// [`NODE_MODULES`] when [`Planner::staged_roots_from_node`].
    fn staged_modules_root(&self) -> String {
        if self.staged_roots_from_node() {
            NODE_MODULES.into()
        } else {
            self.scope.modules_root()
        }
    }

    /// `<modules root>/all/<Name>/<version>`, the module file, without its
    /// `.lua`, that decides between a staged rebuild and plain `eb`.
    pub fn module_base(&self, line: &ListLine) -> Option<String> {
        module_rel(&line.easyconfig).map(|rel| format!("{}/all/{rel}", self.staged_modules_root()))
    }

    /// `<log_dir>/<stem>.rebuild-mode`, where the build of a line that
    /// [`Planner::is_staged`] writes `staged` or `plain`.
    pub fn rebuild_mode_file(&self, stem: &str) -> PathBuf {
        PathBuf::from(format!("{}/{stem}.rebuild-mode", self.scope.log_dir()))
    }

    /// eb-staged-rebuild run id of one line: `ebp-` and the first 16
    /// hexadecimal digits of the SHA-256 of `<run-id>-<stem>`. That tool
    /// refuses a run id it has seen before, so each line gets its own, and
    /// names the line's generation directory after it. EasyBuild names an
    /// install's lock after the whole install path, `/` turned into `_`, in
    /// one file name, so `<run-id>-<stem>` itself, which repeats the package
    /// name of the install path, ran past 255 bytes under a deep tree.
    pub fn staged_run_id(&self, stem: &str) -> String {
        use sha2::{Digest, Sha256};
        let d = Sha256::digest(format!("{}-{stem}", self.scope.run_id).as_bytes());
        let hex: String = d.iter().take(8).map(|b| format!("{b:02x}")).collect();
        format!("ebp-{hex}")
    }

    /// `<state root>/.lock`, the lock a staged line waits
    /// `rebuild.lock_timeout` for. Without `rebuild.state_root` the state
    /// root is eb-staged-rebuild's default: `env_root`, the
    /// EB_STAGED_REBUILD_STATE_ROOT it sees, else `.eb-staged-rebuild` next to
    /// the software tree.
    pub fn state_root_lock(&self, env_root: Option<&str>) -> PathBuf {
        let root = self
            .scope
            .state_root()
            .or_else(|| env_root.filter(|r| !r.is_empty()).map(str::to_string))
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let software = PathBuf::from(self.staged_software_root());
                let parent = software.parent().unwrap_or(Path::new("/"));
                parent.join(".eb-staged-rebuild")
            });
        root.join(".lock")
    }

    /// Why a rebuild line on a staged target builds with plain `eb` before
    /// it runs: its file name gives no `Name/version` to look for.
    pub fn in_place_reason(&self, line: &ListLine) -> Option<String> {
        if !self.staged_enabled() || !wants_rebuild(line) || self.is_staged(line) {
            return None;
        }
        Some(format!(
            "no module file {}/all/<Name>/<version>[.lua] to look for; the rebuild runs as plain eb",
            self.staged_modules_root()
        ))
    }

    /// Why the build of a staged line ran as plain `eb`, when the node that
    /// built it found no module file.
    pub fn plain_rebuild_reason(&self, line: &ListLine) -> String {
        format!(
            "no module file {}[.lua] on the node that built it; the rebuild ran as plain eb",
            self.module_base(line).unwrap_or_default()
        )
    }

    /// `<log_dir>/<stem>.stdout.log`, the output of the line's build.
    pub fn log_stdout(&self, stem: &str) -> String {
        format!("{}/{}.stdout.log", self.scope.log_dir(), stem)
    }

    /// `<log_dir>/easybuild-logs/<stem>`, the line's `--tmp-logdir` with
    /// `logs.keep_failed`.
    pub fn tmp_logdir(&self, stem: &str) -> String {
        format!("{}/easybuild-logs/{}", self.scope.log_dir(), stem)
    }

    /// `<log_dir>/build-batch-<unit>-<batch>.stdout.log`, the outer output of
    /// one grouped prelude or `cpu-prerequisites` allocation.
    pub fn batch_log_stdout(&self, unit_name: &str, batch_index: usize) -> String {
        format!(
            "{}/build-batch-{}-{}.stdout.log",
            self.scope.log_dir(),
            unit_name,
            batch_index
        )
    }

    /// `<log_dir>/build/batch-<unit>-<batch>`, the directory holding the
    /// typed `spec.json`, `report.json`, and per-line logs of one grouped
    /// prelude allocation.
    pub fn batch_dir(&self, unit_name: &str, batch_index: usize) -> PathBuf {
        PathBuf::from(format!(
            "{}/build/batch-{}-{}",
            self.scope.log_dir(),
            unit_name,
            batch_index
        ))
    }

    /// `<batch_dir>/spec.json`, the typed [`crate::batch::BatchSpec`] read by
    /// `eb-pipeline run-batch`.
    pub fn batch_spec_path(&self, unit_name: &str, batch_index: usize) -> PathBuf {
        self.batch_dir(unit_name, batch_index).join("spec.json")
    }

    /// `<batch_dir>/report.json`, the typed [`crate::batch::BatchReport`]
    /// written atomically by `eb-pipeline run-batch`.
    pub fn batch_report_path(&self, unit_name: &str, batch_index: usize) -> PathBuf {
        self.batch_dir(unit_name, batch_index).join("report.json")
    }

    /// Effective prelude batching mode from `[shards]` (defaults to `Waves`).
    pub fn prelude_batching(&self) -> crate::schema::PreludeBatching {
        self.site()
            .shards
            .as_ref()
            .map(|s| s.prelude_batching)
            .unwrap_or_default()
    }

    /// Effective intra-wave concurrency for a grouped batch. Clamped to `1`
    /// unless `batch.verified_waves` is true.
    pub fn batch_concurrency(&self, batch: &BuildBatch) -> u32 {
        let configured = self
            .site()
            .shards
            .as_ref()
            .map(|s| s.prelude_concurrency.max(1))
            .unwrap_or(1);
        if batch.verified_waves {
            configured
        } else {
            1
        }
    }

    /// Plan how `active_indices` (zero-based indices into `unit.lines`) are
    /// grouped into scheduler allocations.
    ///
    /// Non-prelude units (`All`, `Shard`), single-line units, and
    /// `PreludeBatching::Line` always emit one single-line batch per line.
    /// Multi-line `CpuPrerequisites` and `Prelude` units group independent
    /// dependency waves into shared allocations according to
    /// `shards.prelude_batching` and `shards.prelude_max_batch`.
    ///
    /// A CPU-role unit whose build goes through the target's command route
    /// is never grouped: the route launches one build line at a time (a KVM
    /// guest per line, say) and has no form for a `run-batch` allocation.
    pub fn unit_batches(&self, unit: &Unit, active_indices: &[usize]) -> Vec<BuildBatch> {
        use crate::schema::PreludeBatching;
        let mode = self.prelude_batching();
        let routed = unit.role == Role::Cpu && self.scope.is_routed("build");
        if !unit.kind.is_prelude()
            || mode == PreludeBatching::Line
            || routed
            || active_indices.len() <= 1
        {
            return active_indices
                .iter()
                .enumerate()
                .map(|(index, &li)| BuildBatch {
                    index,
                    waves: vec![vec![li]],
                    verified_waves: false,
                })
                .collect();
        }
        let active_set: BTreeSet<usize> = active_indices.iter().copied().collect();
        let (waves, verified_waves): (Vec<Vec<usize>>, bool) = if !unit.waves.is_empty() {
            let filtered: Vec<Vec<usize>> = unit
                .waves
                .iter()
                .map(|w| {
                    w.iter()
                        .copied()
                        .filter(|i| active_set.contains(i))
                        .collect::<Vec<_>>()
                })
                .filter(|w| !w.is_empty())
                .collect();
            if filtered.is_empty() {
                (vec![active_indices.to_vec()], false)
            } else {
                (filtered, true)
            }
        } else {
            (vec![active_indices.to_vec()], false)
        };
        let max_batch = self
            .site()
            .shards
            .as_ref()
            .map(|s| s.prelude_max_batch as usize)
            .unwrap_or(0);

        let mut out: Vec<BuildBatch> = Vec::new();
        match mode {
            PreludeBatching::Unit => {
                if max_batch == 0 {
                    out.push(BuildBatch {
                        index: 0,
                        waves,
                        verified_waves,
                    });
                } else {
                    let mut cur_waves: Vec<Vec<usize>> = Vec::new();
                    let mut cur_count = 0usize;
                    for wave in waves {
                        let mut rest = wave.as_slice();
                        while !rest.is_empty() {
                            if cur_count == max_batch {
                                out.push(BuildBatch {
                                    index: out.len(),
                                    waves: std::mem::take(&mut cur_waves),
                                    verified_waves,
                                });
                                cur_count = 0;
                            }
                            let take = (max_batch - cur_count).min(rest.len());
                            cur_waves.push(rest[..take].to_vec());
                            cur_count += take;
                            rest = &rest[take..];
                        }
                    }
                    if !cur_waves.is_empty() {
                        out.push(BuildBatch {
                            index: out.len(),
                            waves: cur_waves,
                            verified_waves,
                        });
                    }
                }
            }
            PreludeBatching::Waves => {
                for wave in waves {
                    if max_batch == 0 || wave.len() <= max_batch {
                        out.push(BuildBatch {
                            index: out.len(),
                            waves: vec![wave],
                            verified_waves,
                        });
                    } else {
                        for chunk in wave.chunks(max_batch) {
                            out.push(BuildBatch {
                                index: out.len(),
                                waves: vec![chunk.to_vec()],
                                verified_waves,
                            });
                        }
                    }
                }
            }
            PreludeBatching::Line => unreachable!("handled above"),
        }
        out
    }

    /// The command that builds `line`, logged as `stem`, with the launch
    /// arguments of `role`: `eb`, or `eb-staged-rebuild run` for a staged
    /// rebuild. `eb` gets `run`, the unit's execution line for it
    /// ([`Unit::exec_line`]).
    pub fn build_cmd(
        &self,
        role: Role,
        line: &ListLine,
        run: &ListLine,
        stem: &str,
    ) -> Result<Cmd, Fail> {
        let mut inner = self.build_line_inner(line, run, stem)?;
        inner.env.extend(self.scope.hardware_env(role));
        inner.env.extend(self.route_env(role, "build"));
        Ok(Cmd {
            name: format!("build:{stem}"),
            argv: self.wrapped(role, "build", inner.argv, true)?,
            env: inner.env,
            note: inner.note,
        })
    }

    /// Build command (`eb`, a `build_wrappers` wrapper around it, or the
    /// staged-rebuild dispatch), per-line environment, and note for one line,
    /// before scheduler and module wrapping.
    fn build_line_inner(
        &self,
        line: &ListLine,
        run: &ListLine,
        stem: &str,
    ) -> Result<LineInner, Fail> {
        self.check_line(line)?;
        let mut staged: Vec<String> = Vec::new();
        let mut note = self.in_place_reason(line);
        if self.is_staged(line) {
            let r = self.site().rebuild_on().expect("rebuild active");
            staged = vec![
                Tool::EbStagedRebuild.bin(self.site()),
                "run".into(),
                "--software".into(),
                self.staged_software_root(),
                "--modules".into(),
                self.staged_modules_root(),
                "--backend".into(),
                r.backend.clone(),
                "--run-id".into(),
                self.staged_run_id(stem),
            ];
            if let Some(s) = self.scope.state_root() {
                staged.push("--state-root".into());
                staged.push(s);
            }
            staged.push("--lock-timeout".into());
            staged.push(r.lock_timeout.to_string());
            if let Some(g) = r.grace_hours {
                staged.push("--grace-hours".into());
                staged.push(g.to_string());
            }
            if let Some(p) = &r.prepare {
                staged.push("--prepare".into());
                staged.push(p.clone());
            } else if let Some(l) = self.site().licences_on().filter(|l| !l.gids.is_empty()) {
                // eb-pipeline prepares the stage itself: the line's licence
                // group, by the id the site file gives it.
                staged.push("--prepare".into());
                staged.push(crate::util::self_exe());
                staged.push("--prepare-arg=exec".into());
                staged.push("--prepare-arg=staged-prepare".into());
                let (name, version) = crate::util::package_of(&line.easyconfig);
                if let Some(g) = crate::resolve::licence_group(l, &name, version.as_deref()) {
                    staged.push(format!("--prepare-arg=--gid={}", l.gids[&g]));
                }
            }
            if let Some(c) = self.scope.ledger_config() {
                staged.push("--ledger-config".into());
                staged.push(c);
            }
            staged.push("--".into());
            note = Some(format!(
                "a staged rebuild when the build node has the module file, else plain eb; \
                 a staged rebuild's exit 2 is a refusal, 75 is pending; \
                 eb-staged-rebuild run id {} is {}-{stem}",
                self.staged_run_id(stem),
                self.scope.run_id
            ));
        }
        let mut options = run.args.clone();
        if self.site().logs_on().is_some_and(|l| l.keep_failed) {
            options.push(format!("--tmp-logdir={}", self.tmp_logdir(stem)));
        }
        let mut env = self.scope.line_env(&line.easyconfig);
        let options = self.with_hooks_chain(options, &mut env);
        let wrapper = self.site().build_wrapper(&line.easyconfig);
        let mut inner: Vec<String> = wrapper.map(<[String]>::to_vec).unwrap_or_default();
        inner.push("eb".into());
        push_eb_line(&mut inner, &run.easyconfig, options.clone());
        if !staged.is_empty() {
            if wrapper.is_some() {
                return Err(Fail::new(
                    exit::USAGE,
                    format!(
                        "{}: build_wrappers names a wrapper for a line that is a staged rebuild; eb-staged-rebuild runs eb itself, so drop the wrapper or the rebuild",
                        line.easyconfig
                    ),
                ));
            }
            push_eb_line(&mut staged, &run.easyconfig, options);
            let plain = std::mem::take(&mut inner);
            // On the node that builds the line: a staged rebuild when the
            // module file is there, with the physical roots there, else plain
            // eb; see `crate::exec::rebuild`.
            let node = self.staged_roots_from_node();
            let module = if node {
                module_rel(&line.easyconfig)
            } else {
                self.module_base(line)
            };
            inner = vec![
                crate::util::self_exe(),
                "exec".into(),
                "rebuild".into(),
                "--module".into(),
                module.expect("a staged line has a module path"),
                "--mode-file".into(),
                self.rebuild_mode_file(stem).display().to_string(),
            ];
            if node {
                inner.push("--roots-from-env".into());
            }
            inner.extend(["--staged".into(), staged.len().to_string(), "--".into()]);
            inner.extend(staged);
            inner.extend(plain);
        }
        Ok(LineInner {
            argv: inner,
            env,
            note,
        })
    }

    /// Build the typed [`crate::batch::BatchSpec`] for one grouped allocation
    /// of `unit`; `stems` are the unit's log stems, one per line.
    pub fn build_batch_spec(
        &self,
        unit: &Unit,
        batch: &BuildBatch,
        stems: &[String],
    ) -> Result<crate::batch::BatchSpec, Fail> {
        let dir = self.batch_dir(&unit.name, batch.index);
        let mut waves = Vec::with_capacity(batch.waves.len());
        for wave in &batch.waves {
            let mut items = Vec::with_capacity(wave.len());
            for &li in wave {
                let stem = &stems[li];
                let inner = self.build_line_inner(&unit.lines[li], unit.exec_line(li), stem)?;
                items.push(crate::batch::BatchItem {
                    stem: stem.clone(),
                    argv: inner.argv,
                    env: inner.env,
                    log_path: dir.join(format!("{stem}.stdout.log")),
                });
            }
            waves.push(items);
        }
        Ok(crate::batch::BatchSpec {
            concurrency: self.batch_concurrency(batch),
            waves,
        })
    }

    /// One grouped allocation command running `<runner_bin> run-batch --spec
    /// <spec.json> --report <report.json>` under a single scheduler launch,
    /// module initialization, and route invocation.
    pub fn build_batch_cmd(
        &self,
        unit: &Unit,
        batch: &BuildBatch,
        stems: &[String],
        runner_bin: &str,
    ) -> Result<Cmd, Fail> {
        let spec = self.build_batch_spec(unit, batch, stems)?;
        let total_lines: usize = spec.waves.iter().map(Vec::len).sum();
        let inner = vec![
            runner_bin.to_string(),
            "run-batch".into(),
            "--spec".into(),
            self.batch_spec_path(&unit.name, batch.index)
                .display()
                .to_string(),
            "--report".into(),
            self.batch_report_path(&unit.name, batch.index)
                .display()
                .to_string(),
        ];
        let mut env = self.scope.hardware_env(unit.role);
        env.extend(self.route_env(unit.role, "build"));
        let note = Some(format!(
            "grouped allocation for {} batch {}: {total_lines} line(s) across {} wave(s) (concurrency {})",
            unit.name,
            batch.index,
            spec.waves.len(),
            spec.concurrency
        ));
        Ok(Cmd {
            name: format!("build-batch:{}:{}", unit.name, batch.index),
            argv: self.wrapped(unit.role, "build", inner, true)?,
            env,
            note,
        })
    }

    /// The `eb-keep-logs failed` command for the line logged as `stem`, which
    /// failed with exit `status`.
    pub fn keep_failed_cmd(&self, stem: &str, status: &str) -> Result<Cmd, Fail> {
        let a = vec![
            Tool::EbKeepLogs.bin(self.site()),
            "failed".into(),
            status.to_string(),
            stem.to_string(),
            self.scope.log_dir(),
            self.tmp_logdir(stem),
        ];
        // `failed` reads the log path `eb --last-log` prints; without a
        // terminal, EasyBuild's default style wraps it at 80 columns.
        let env = BTreeMap::from([("EASYBUILD_OUTPUT_STYLE".to_string(), "basic".to_string())]);
        Ok(Cmd {
            name: format!("keep-failed:{stem}"),
            argv: self.wrapped(Role::Short, "logs", a, true)?,
            env,
            note: Some("runs after a failed line".into()),
        })
    }

    /// The line's options and environment with `modules.eessi.hooks_chain`
    /// applied: the chain file as the one `--hooks`, and the line's own file
    /// as EB_SITE_HOOKS. Unchanged without a chain.
    fn with_hooks_chain(
        &self,
        options: Vec<String>,
        env: &mut BTreeMap<String, String>,
    ) -> Vec<String> {
        let Some(chain) = self
            .site()
            .eessi_on()
            .and_then(|e| e.hooks_chain.as_deref())
        else {
            return options;
        };
        let (options, site) = chain_hooks(options, chain);
        if let Some(f) = site {
            env.insert("EB_SITE_HOOKS".into(), f);
        }
        options
    }

    /// Whether `line`'s package is licensed: in `licences.groups` or in
    /// `[licences.required]`, with the licence gate on.
    pub fn is_licensed(&self, line: &ListLine) -> bool {
        let Some(l) = self.site().licences_on() else {
            return false;
        };
        let (name, _) = crate::util::package_of(&line.easyconfig);
        l.groups.contains_key(&name)
            || l.required
                .as_ref()
                .is_some_and(|r| r.software.contains(&name))
    }

    /// The licence step for `line`, which `eb` ran as `run`, logged as
    /// `stem`, after its build ended as `status` with exit `code`: the
    /// `licences.apply` command, or with `licences.gids` eb-pipeline's own
    /// `exec licence-apply`; `None` without either or for a line whose
    /// package is not licensed. It runs in the line's environment, with its
    /// modules loaded, so EB_PIPELINE_LICENCE_GROUP is there when the
    /// package has a group at the line's version and EasyBuild's install
    /// path is the line's.
    pub fn licence_apply_cmd(
        &self,
        line: &ListLine,
        run: &ListLine,
        stem: &str,
        status: &str,
        code: &str,
    ) -> Result<Option<Cmd>, Fail> {
        let Some(l) = self.site().licences_on() else {
            return Ok(None);
        };
        if !self.is_licensed(line) {
            return Ok(None);
        }
        let inner = match (&l.apply, l.gids.is_empty()) {
            (Some(cmd), _) => crate::util::split_args(cmd)?,
            (None, false) => self.licence_step(l, line, run, stem, status),
            (None, true) => return Ok(None),
        };
        let mut env = self.scope.line_env(&line.easyconfig);
        env.insert("EB_PIPELINE_LINE_STATUS".into(), status.to_string());
        env.insert("EB_PIPELINE_LINE_EXIT".into(), code.to_string());
        env.insert("EB_PIPELINE_EASYCONFIG".into(), line.easyconfig.clone());
        env.insert("EB_PIPELINE_LINE_OPTIONS".into(), line.args.join(" "));
        Ok(Some(Cmd {
            name: format!("licence-apply:{stem}"),
            argv: self.wrapped(Role::Short, "licences", inner, true)?,
            env,
            note: Some("runs after every build of a licensed line".into()),
        }))
    }

    /// `eb-pipeline exec licence-apply` for `line`, which `eb` ran as `run`.
    fn licence_step(
        &self,
        l: &crate::schema::Licences,
        line: &ListLine,
        run: &ListLine,
        stem: &str,
        status: &str,
    ) -> Vec<String> {
        let mut a = vec![
            crate::util::self_exe(),
            "exec".into(),
            "licence-apply".into(),
            format!("--easyconfig={}", line.easyconfig),
        ];
        if run.easyconfig.starts_with('/') {
            a.push(format!("--recipe={}", run.easyconfig));
        } else {
            a.push("--robot-paths-from-eb".into());
        }
        a.push(format!("--status={status}"));
        for o in &run.args {
            a.push(format!("--line-option={o}"));
        }
        a.push(format!("--log-dir={}", self.scope.log_dir()));
        a.push(format!("--stem={stem}"));
        let mut licensed: Vec<&String> = l.groups.keys().collect();
        if let Some(r) = &l.required {
            licensed.extend(&r.software);
        }
        licensed.sort();
        licensed.dedup();
        for n in licensed {
            a.push(format!("--licensed={n}"));
        }
        for (n, g) in &l.groups {
            a.push(format!("--group={n}={g}:{}", l.gids[g]));
        }
        for (n, v) in &l.below_version {
            a.push(format!("--below={n}={v}"));
        }
        a
    }

    /// `eb-keep-logs rotate` of the log root; with `lock_timeout`, it gives
    /// up at once on the lock another rotate holds. `run` leaves the option
    /// out for an eb-keep-logs whose `--help` does not list it.
    pub fn rotate_cmd(&self, lock_timeout: bool) -> Result<Option<Cmd>, Fail> {
        let Some(l) = self.site().logs_on() else {
            return Ok(None);
        };
        let Some(r) = &l.rotate else {
            return Ok(None);
        };
        let mut a = vec![
            Tool::EbKeepLogs.bin(self.site()),
            "rotate".into(),
            self.site().filesystems.log_root.clone(),
            "--compress-after".into(),
            r.compress_after_days.to_string(),
        ];
        if let Some(d) = r.delete_after_days {
            a.push("--delete-after".into());
            a.push(d.to_string());
        }
        if lock_timeout {
            // The run holds .eb-pipeline-rotate.lock alone while rotate runs,
            // and every run under the log root that starts meanwhile waits
            // for it; the rotate that holds eb-keep-logs' lock does this
            // rotation's work.
            a.push("--lock-timeout".into());
            a.push("0".into());
        }
        Ok(Some(Cmd {
            name: "rotate".into(),
            argv: self.wrapped(Role::Short, "logs", a, false)?,
            // eb-keep-logs counts a run's age from the local midnight of the
            // date in its name, and run directories are named in UTC.
            env: BTreeMap::from([("TZ".to_string(), "UTC".to_string())]),
            note: lock_timeout.then(|| {
                "without --lock-timeout 0 when `eb-keep-logs --help` does not list it, as in eb-keep-logs 0.2.1".into()
            }),
        }))
    }

    /// `<log_root>/.eb-pipeline-rotate.lock`, with `[logs.rotate]` set. A
    /// run holds it shared while it writes logs and rotates only when it can
    /// take it alone. eb-keep-logs takes a lock of its own, `keep_logs_lock`,
    /// which keeps two rotates apart but not a rotate and a run that is
    /// still writing, and never takes this one: whatever takes both takes
    /// this one first. eb-keep-logs 0.2.1 takes no lock.
    pub fn rotate_lock(&self) -> Option<PathBuf> {
        self.site().logs_on()?.rotate.as_ref()?;
        Some(PathBuf::from(&self.site().filesystems.log_root).join(".eb-pipeline-rotate.lock"))
    }

    /// `<log_root>/.eb-keep-logs-rotate.lock`, which `eb-keep-logs rotate`
    /// holds alone for the whole rotation where it takes a lock of its own.
    pub fn keep_logs_lock(&self) -> PathBuf {
        PathBuf::from(&self.site().filesystems.log_root).join(".eb-keep-logs-rotate.lock")
    }

    /// Whether any kept line rebuilds an installed module.
    pub fn any_staged(&self, lines: &[ListLine]) -> Result<bool, Fail> {
        let (kept, _) = self.select_lines(lines)?;
        Ok(kept.iter().any(|l| self.is_staged(l)))
    }

    /// Why the checks phase is absent, when `check_cmd` returns none.
    pub fn checks_reason(&self, any_staged: bool) -> &'static str {
        let Some(c) = self.site().checks_on() else {
            return "not configured";
        };
        let empty = c
            .command
            .as_ref()
            .map(|s| s.trim().is_empty())
            .unwrap_or(true);
        if empty {
            return "not configured";
        }
        if c.when == "staged" && !any_staged {
            return "no staged rebuild in this list";
        }
        "not configured"
    }

    /// The site test command, or none when the phase does not apply.
    pub fn check_cmd(&self, any_staged: bool) -> Result<Option<Cmd>, Fail> {
        let Some(c) = self.site().checks_on() else {
            return Ok(None);
        };
        let Some(command) = c.command.as_ref().filter(|s| !s.trim().is_empty()) else {
            return Ok(None);
        };
        if c.when == "staged" && !any_staged {
            return Ok(None);
        }
        let mut env = BTreeMap::new();
        env.insert(
            "EB_PIPELINE_CHECK_SOFTWARE".into(),
            self.scope.software_root(),
        );
        env.insert(
            "EB_PIPELINE_CHECK_MODULES".into(),
            self.scope.modules_root(),
        );
        env.insert("EB_PIPELINE_CHECK_RUN_ID".into(), self.scope.run_id.clone());
        env.insert("EB_PIPELINE_CHECK_LOG_DIR".into(), self.scope.log_dir());
        env.insert(
            "EB_PIPELINE_CHECK_STAGED".into(),
            if any_staged { "1" } else { "0" }.into(),
        );
        let mut argv = self.scope.launch_with(Role::Short, "checks", None)?;
        argv.extend(self.scope.module_wrap());
        argv.extend(self.offline_inner("checks", crate::util::split_args(command)?));
        Ok(Some(Cmd {
            name: "check".into(),
            argv,
            env,
            note: Some(format!("when={}", c.when)),
        }))
    }

    /// Ecosystem-native verification commands for an eb-stack package plan.
    pub fn verification_cmds(&self) -> Result<Vec<Cmd>, Fail> {
        let Some(input) = self
            .package_plan
            .as_ref()
            .filter(|_| self.verify_package_plan)
        else {
            return Ok(Vec::new());
        };
        input
            .verification
            .iter()
            .map(|check| {
                let module = check.module()?;
                let inner = match check {
                    Verification::Pip { .. } => vec!["pip".into(), "check".into()],
                    Verification::R { package, .. } => vec![
                        "Rscript".into(),
                        "--vanilla".into(),
                        "-e".into(),
                        R_DESCRIPTION_CHECK.into(),
                        package.clone(),
                    ],
                };
                let mut env = BTreeMap::new();
                let modules = self
                    .site()
                    .modules
                    .init
                    .iter()
                    .map(String::as_str)
                    .chain(std::iter::once(module.as_str()))
                    .collect::<Vec<_>>()
                    .join(" ");
                env.insert("EB_PIPELINE_MODULES".into(), modules);
                let mut argv = self.scope.launch_with(Role::Short, "verification", None)?;
                argv.extend(crate::resolve::module_wrapper());
                argv.extend(inner);
                Ok(Cmd {
                    name: match check {
                        Verification::Pip { .. } => format!("pip-check:{module}"),
                        Verification::R { .. } => format!("r-description-check:{module}"),
                    },
                    argv,
                    env,
                    note: Some(format!("loads {module}")),
                })
            })
            .collect()
    }

    /// The cache command of the target's `[[caches.targets]]` entry; `None`
    /// without an active `[caches]`, its `command` or such an entry.
    pub fn cache_cmd(&self) -> Result<Option<Cmd>, Fail> {
        let Some(c) = self.site().caches_on() else {
            return Ok(None);
        };
        if c.command.is_none() && c.finalize.is_empty() {
            return Ok(None);
        }
        let Some(entry) = c
            .targets
            .iter()
            .find(|t| t.target == self.scope.target.name)
        else {
            return Ok(None);
        };
        let mut env = BTreeMap::new();
        env.insert("EB_PIPELINE_CACHE_CONFIG".to_string(), entry.config.clone());
        if let Some(b) = &c.bindings {
            env.insert("EB_PIPELINE_CACHE_BINDINGS".into(), b.clone());
        }
        if let Some(m) = entry.init_module.as_ref().or(c.init_module.as_ref()) {
            env.insert("EB_PIPELINE_CACHE_INIT_MODULE".into(), m.clone());
        }
        if let Some(s) = &entry.config_sha256 {
            env.insert("EB_PIPELINE_CACHE_CONFIG_SHA256".into(), s.clone());
        }
        if let Some(s) = &c.bindings_sha256 {
            env.insert("EB_PIPELINE_CACHE_BINDINGS_SHA256".into(), s.clone());
        }
        if !c.modules.is_empty() {
            env.insert("EB_PIPELINE_CACHE_MODULES".into(), c.modules.join(" "));
        }
        if !entry.keep_env.is_empty() {
            env.insert(
                "EB_PIPELINE_CACHE_KEEP_ENV".into(),
                entry.keep_env.join(" "),
            );
        }
        let module_env = &self.site().modules.env;
        if !module_env.is_empty() {
            env.insert(
                "EB_PIPELINE_CACHE_MODULE_ENV".into(),
                serde_json::to_string(module_env)
                    .expect("a validated [[modules.env]] table serializes"),
            );
        }
        let inner = match &c.command {
            Some(command) => crate::util::split_args(command)?,
            None => {
                let mut v = vec![
                    crate::util::self_exe(),
                    "exec".into(),
                    "cache-finalize".into(),
                    "--".into(),
                ];
                v.extend(c.finalize.iter().cloned());
                v
            }
        };
        let mut v = self
            .scope
            .launch_with(Role::Cache, "caches", entry.alloc.as_deref())?;
        v.extend(self.scope.module_wrap());
        v.extend(self.offline_inner("caches", inner));
        Ok(Some(Cmd {
            name: "cache".into(),
            argv: v,
            env,
            note: None,
        }))
    }

    /// Emit a signed per-shard module inventory after a clean build when
    /// `[inventory]` is enabled, so login nodes can answer `eb-stack where`.
    pub fn inventory_cmd(&self) -> Result<Option<Cmd>, Fail> {
        let Some(inv) = self.site().inventory_on() else {
            return Ok(None);
        };
        let Some(out_dir) = inv.out_dir.as_deref().filter(|s| !s.trim().is_empty()) else {
            return Ok(None);
        };
        let modules_dir = inv
            .modules_dir
            .clone()
            .unwrap_or_else(|| format!("{}/all", self.scope.modules_root()));
        let shard = inv
            .shard
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| self.scope.run_id.clone());
        let mut inner = vec![
            Tool::EbWhere.bin(self.site()),
            "emit".into(),
            "--target".into(),
            self.scope.target.name.clone(),
            "--shard".into(),
            shard,
            "--modules-dir".into(),
            modules_dir,
            "--out-dir".into(),
            out_dir.to_string(),
        ];
        if let Some(scope) = &inv.scope {
            inner.push("--scope".into());
            inner.push(scope.clone());
        }
        if let Some(key) = &inv.key {
            inner.push("--key".into());
            inner.push(key.clone());
        }
        let mut v = self.scope.launch_with(Role::Short, "inventory", None)?;
        v.extend(inner);
        Ok(Some(Cmd {
            name: "inventory".into(),
            argv: v,
            env: BTreeMap::new(),
            note: None,
        }))
    }
}

/// Refuse a plan whose `[modules] init` names an EESSI generation other than
/// the one the target's watch record was built against. Building into that
/// prefix would mix the two. The installs are [`crate::watch::built_against_other`],
/// the same walk [`crate::watch::other_eessi`] uses, with no CPU subdirectory:
/// a move that keeps the generation is still watch's check. A site with no
/// `[watch]` table, no recorded install, or no `EESSI/YYYY.MM` module is left
/// as it was. The generation is [`crate::eessi::generation_name`].
pub fn refuse_mixed_generation(p: &Planner) -> Result<(), Fail> {
    if p.scope.site.watch_on().is_none() {
        return Ok(());
    }
    let Some(loaded) = crate::eessi::last_init_generation(&p.scope.site.modules.init) else {
        return Ok(());
    };
    let Some(dir) = p.scope.watch_state_dir() else {
        return Ok(());
    };
    let state =
        crate::watch::load(&dir, &p.scope.target.name).map_err(|e| Fail::new(exit::FAILED, e))?;
    if state.installs.is_empty() {
        return Ok(());
    }
    let other = crate::watch::built_against_other(&state, loaded, None);
    if other.is_empty() {
        return Ok(());
    }
    let mut seen: Vec<(&str, &str)> = Vec::new();
    for (_, install) in &other {
        if !seen
            .iter()
            .any(|(v, s)| *v == install.eessi_version && *s == install.software_subdir)
        {
            seen.push((&install.eessi_version, &install.software_subdir));
        }
    }
    let recorded = seen
        .iter()
        .map(|(version, subdir)| format!("EESSI {version} {subdir}"))
        .collect::<Vec<_>>()
        .join(", ");
    Err(Fail::new(
        exit::REFUSED,
        format!(
            "target {} loads EESSI {loaded} in [modules] init, and {} of {} recorded installs were built against {recorded}; a build into this prefix would mix the two. Give the new EESSI its own prefix. eb-stack stack gap --out-dir DIR writes roots.txt, the easyconfigs the new version lacks, and eb-pipeline plan --list DIR/roots.txt plans that list. Then record the new prefix with watch --adopt",
            p.scope.target.name,
            other.len(),
            state.installs.len(),
        ),
    ))
}

/// Build the whole plan for one target and list.
pub fn build_plan(
    p: &Planner,
    lines: &[ListLine],
    shard_units: Option<&[Unit]>,
) -> Result<Plan, Fail> {
    refuse_mixed_generation(p)?;
    let site = p.scope.site;
    let env = p.scope.env();
    let mut phases = Vec::new();
    let skip = |name: &str, reason: &str| PlanPhase {
        name: name.into(),
        status: "not configured".into(),
        reason: Some(reason.into()),
        role: None,
        env: BTreeMap::new(),
        commands: vec![],
    };
    let planned = |name: &str, role: Option<Role>, commands: Vec<Cmd>| PlanPhase {
        name: name.into(),
        status: "planned".into(),
        reason: None,
        role: role.map(|r| r.name().to_string()),
        env: env.clone(),
        commands,
    };

    // preflight: tool probes
    let mut needed = crate::tools::needed(site);
    if p.offline_bundle.is_some() && !needed.contains(&Tool::EbStack) {
        needed.push(Tool::EbStack);
    }
    let probes: Vec<Cmd> = needed
        .into_iter()
        .filter_map(|t| {
            let min = t.min_version(site);
            if min.is_none() && !(p.offline_bundle.is_some() && t == Tool::EbStack) {
                return None;
            }
            Some(Cmd {
                name: format!("probe:{}", t.key()),
                argv: vec![t.bin(site), "--version".into()],
                env: BTreeMap::new(),
                note: min.map(|min| format!("min_version {min}")),
            })
        })
        .collect();
    phases.push(PlanPhase {
        name: "preflight".into(),
        status: "planned".into(),
        reason: None,
        role: None,
        env: BTreeMap::new(),
        commands: probes,
    });

    phases.push(if site.licences_on().is_some() {
        PlanPhase {
            name: "licences".into(),
            status: "planned".into(),
            reason: None,
            role: None,
            env: BTreeMap::new(),
            commands: vec![],
        }
    } else {
        skip("licences", "not configured")
    });

    // shard units come from the selected list, so only the whole list is filtered
    let (kept, deselected) = p.select_lines(lines)?;
    // Before any phase is planned: a line that `[list]` refuses stops the
    // plan, and with it the run, whichever unit it is in.
    for l in kept.iter().chain(
        shard_units
            .unwrap_or_default()
            .iter()
            .flat_map(|u| &u.lines),
    ) {
        p.check_line(l)?;
    }
    let boundary = site.resume_on().is_some_and(|r| r.shards >= 2) && site.shards_on().is_none();
    if site.shards_on().is_some() || boundary {
        for l in &kept {
            // stack shard splits the line on white space and does not drop
            // quotes. A word with a space or a quote is a different word to
            // it than to the build, so the plan would not be the line's plan.
            let split = l.raw.split_whitespace();
            let words =
                std::iter::once(l.easyconfig.as_str()).chain(l.args.iter().map(String::as_str));
            if !split.eq(words) {
                let ending = if site.shards_on().is_some() {
                    "or run without [shards]"
                } else {
                    "or set [resume] shards below 2"
                };
                return Err(Fail::usage(format!(
                    "build list line `{}`: stack shard reads words split on white space, and those words are not this line's arguments; write each argument without a space or a quote, {ending}",
                    l.raw
                )));
            }
        }
    }
    let mut shard_cmds = Vec::new();
    if !kept.is_empty() && site.resume_on().is_some() {
        shard_cmds.push(p.order_cmd(&kept)?);
    }
    if site.shards_on().is_some() {
        shard_cmds.push(p.shard_cmd()?);
    } else if boundary && !kept.is_empty() {
        shard_cmds.push(p.boundary_shard_cmd()?);
    }
    phases.push(if shard_units.is_some() {
        PlanPhase {
            name: "shard".into(),
            status: "reused".into(),
            reason: Some("using the supplied shard plan".into()),
            role: None,
            env: BTreeMap::new(),
            commands: vec![],
        }
    } else if shard_cmds.is_empty() {
        skip("shard", "not configured")
    } else {
        planned("shard", Some(Role::Plan), shard_cmds)
    });
    let units: Vec<Unit> = match shard_units {
        Some(u) if !u.is_empty() => u.to_vec(),
        _ if p.scope.target.select.is_some() && kept.is_empty() => vec![],
        _ => vec![Unit {
            name: "all".into(),
            kind: UnitKind::All,
            role: Role::Build,
            lines: kept.clone(),
            footprint: None,
            exec_lines: None,
            waves: Vec::new(),
        }],
    };
    let mut seq = StemSeq::default();
    let stems: Vec<Vec<String>> = units
        .iter()
        .map(|u| u.lines.iter().map(|l| seq.next(&l.easyconfig)).collect())
        .collect();
    phases.push(if site.sources_on().is_some() {
        let offline_lines: Vec<ListLine> = units
            .iter()
            .flat_map(|unit| unit.lines.iter().cloned())
            .collect();
        let mut cmds = p.offline_planner_cmds(&offline_lines)?;
        for (u, ss) in units.iter().zip(&stems) {
            for (l, s) in u.lines.iter().zip(ss) {
                cmds.push(p.prefetch_cmd(l, s, u.role)?);
            }
        }
        planned("sources", Some(Role::Short), cmds)
    } else {
        skip("sources", "not configured")
    });

    phases.push(match site.admission_on() {
        None => skip("admission", "not configured"),
        Some(a) if !a.observes_quota() || a.reservations.is_none() => {
            if a.required {
                PlanPhase {
                    name: "admission".into(),
                    status: "refused".into(),
                    reason: Some(
                        "admission.required is set but the quota source (quota_gpfs or quota_json) or reservations is missing".into(),
                    ),
                    role: None,
                    env: BTreeMap::new(),
                    commands: vec![],
                }
            } else {
                skip("admission", "not configured")
            }
        }
        Some(a) => {
            let mut cmds = Vec::new();
            for u in &units {
                let fp = u.footprint.or(a.default_footprint).unwrap_or(0);
                cmds.push(p.admission_cmd(&u.name, fp)?);
            }
            planned("admission", Some(Role::Short), cmds)
        }
    });

    let mut cmds = Vec::new();
    for (u, ss) in units.iter().zip(&stems) {
        let all_indices: Vec<usize> = (0..u.lines.len()).collect();
        for batch in p.unit_batches(u, &all_indices) {
            let indices = batch.line_indices();
            let grouped = indices.len() > 1;
            if grouped {
                cmds.push(p.build_batch_cmd(u, &batch, ss, "eb-pipeline")?);
            }
            for i in indices {
                let (l, s) = (&u.lines[i], &ss[i]);
                if !grouped {
                    cmds.push(p.build_cmd(u.role, l, u.exec_line(i), s)?);
                }
                if site.logs_on().is_some_and(|l| l.keep_failed) {
                    cmds.push(p.keep_failed_cmd(s, "<exit-status>")?);
                }
                if let Some(c) =
                    p.licence_apply_cmd(l, u.exec_line(i), s, "<line-status>", "<exit-status>")?
                {
                    cmds.push(c);
                }
            }
        }
    }
    phases.push(planned("build", Some(Role::Build), cmds));

    let any_staged = units.iter().flat_map(|u| &u.lines).any(|l| p.is_staged(l));
    phases.push(match p.check_cmd(any_staged)? {
        Some(c) => planned("checks", Some(Role::Short), vec![c]),
        None => skip("checks", p.checks_reason(any_staged)),
    });

    if p.package_plan.is_some() {
        let commands = p.verification_cmds()?;
        phases.push(if p.verify_package_plan {
            planned("verification", Some(Role::Short), commands)
        } else {
            skip("verification", "not requested")
        });
    }

    phases.push(match p.cache_cmd()? {
        Some(c) => planned("caches", Some(Role::Cache), vec![c]),
        None => skip("caches", "not configured"),
    });

    if let Some(c) = p.inventory_cmd()? {
        phases.push(planned("inventory", Some(Role::Short), vec![c]));
    }

    phases.push(match p.rotate_cmd(true)? {
        Some(c) => planned("logs", Some(Role::Short), vec![c]),
        None => skip("logs", "not configured"),
    });

    Ok(Plan {
        schema_version: 1,
        kind: "plan".into(),
        site: site.site.name.clone(),
        target: p.scope.target.name.clone(),
        build_type: p.scope.build_name().to_string(),
        run_id: p.scope.run_id.clone(),
        list: p.list_path.clone(),
        package_plan_digest: p.package_plan.as_ref().map(|input| input.digest.clone()),
        log_dir: p.scope.log_dir(),
        lines: lines.len(),
        selected: p.scope.target.select.as_ref().map(|_| kept.len()),
        selected_list: p.selected_list_path().map(|x| x.display().to_string()),
        phases,
        deselected,
        input_attestation: None,
    })
}

/// Render a command as one shell-quoted line.
pub fn shell_line(c: &Cmd) -> String {
    let mut s = String::new();
    for (k, v) in &c.env {
        s.push_str(&format!("{k}={} ", quote(v)));
    }
    s.push_str(
        &c.argv
            .iter()
            .map(|a| quote(a))
            .collect::<Vec<_>>()
            .join(" "),
    );
    s
}

/// Whether `name` is one path component that names a file: not empty, not
/// `.` or `..`, and without a separator, a backslash or a NUL.
fn is_one_name(name: &str) -> bool {
    let path = Path::new(name);
    !name.is_empty()
        && !name.contains('\0')
        && !name.contains('\\')
        && path.components().count() == 1
        && matches!(
            path.components().next(),
            Some(std::path::Component::Normal(_))
        )
}

/// A shard-plan `file` value: one name in `dir`, never an absolute path or
/// a path that leaves the directory. `stack shard` writes `prelude.list`,
/// `cpu-prerequisites.list` and `shard-NN.list` beside `plan.json`.
fn shard_list_path(dir: &Path, file: &str) -> Result<PathBuf, Fail> {
    let path = Path::new(file);
    if !is_one_name(file) {
        return Err(Fail::new(
            exit::FAILED,
            format!(
                "shard plan file `{file}` is not a file name in {}",
                dir.display()
            ),
        ));
    }
    Ok(dir.join(path))
}

/// Parse and validate an optional `waves` array from a `plan.json` unit entry.
///
/// Each wave must carry a non-empty `line_indices` array of zero-based indices
/// into the unit's list file, and together the waves must partition
/// `0..line_count` without duplicates or out-of-range indices. When `waves` is
/// absent or null (for instance from an older `eb-stack` binary), returns an
/// empty `Vec`.
fn parse_unit_waves(
    plan_path: &Path,
    unit_name: &str,
    value: &serde_json::Value,
    line_count: usize,
) -> Result<Vec<Vec<usize>>, Fail> {
    if value.is_null() {
        return Ok(Vec::new());
    }
    let Some(arr) = value.as_array() else {
        return Err(Fail::new(
            exit::FAILED,
            format!(
                "{}: {unit_name}.waves must be an array or null",
                plan_path.display()
            ),
        ));
    };
    if arr.is_empty() {
        return Ok(Vec::new());
    }
    let mut waves = Vec::with_capacity(arr.len());
    let mut seen = BTreeSet::new();
    for (wi, w) in arr.iter().enumerate() {
        let Some(indices) = w["line_indices"].as_array() else {
            return Err(Fail::new(
                exit::FAILED,
                format!(
                    "{}: {unit_name}.waves[{wi}].line_indices must be an array",
                    plan_path.display()
                ),
            ));
        };
        if indices.is_empty() {
            return Err(Fail::new(
                exit::FAILED,
                format!(
                    "{}: {unit_name}.waves[{wi}].line_indices must not be empty",
                    plan_path.display()
                ),
            ));
        }
        let mut wave = Vec::with_capacity(indices.len());
        for raw_idx in indices {
            let Some(idx_u64) = raw_idx.as_u64() else {
                return Err(Fail::new(
                    exit::FAILED,
                    format!(
                        "{}: {unit_name}.waves[{wi}].line_indices entries must be integers",
                        plan_path.display()
                    ),
                ));
            };
            let idx = idx_u64 as usize;
            if idx >= line_count {
                return Err(Fail::new(
                    exit::FAILED,
                    format!(
                        "{}: {unit_name}.waves[{wi}] index {idx} out of range (len {line_count})",
                        plan_path.display()
                    ),
                ));
            }
            if !seen.insert(idx) {
                return Err(Fail::new(
                    exit::FAILED,
                    format!(
                        "{}: {unit_name}.waves contains duplicate line index {idx}",
                        plan_path.display()
                    ),
                ));
            }
            wave.push(idx);
        }
        waves.push(wave);
    }
    if seen.len() != line_count {
        return Err(Fail::new(
            exit::FAILED,
            format!(
                "{}: {unit_name}.waves covers {} of {line_count} line(s)",
                plan_path.display(),
                seen.len()
            ),
        ));
    }
    Ok(waves)
}

/// Read the units a `stack shard` run wrote into `dir`.
pub fn read_units(dir: &Path) -> Result<Vec<Unit>, Fail> {
    let plan_path = dir.join("plan.json");
    let (_, v) = exit::read_json_output(&plan_path, "eb-stack stack shard", exit::FAILED)?;
    for (key, shape) in [
        ("cpu_prerequisites", v["cpu_prerequisites"].is_object()),
        ("prelude", v["prelude"].is_object()),
        ("shards", v["shards"].is_array()),
    ] {
        if !shape && !v[key].is_null() {
            let wanted = if key == "shards" {
                "an array"
            } else {
                "an object"
            };
            return Err(Fail::new(
                exit::FAILED,
                format!("{}: {key} must be {wanted} or null", plan_path.display()),
            ));
        }
    }
    // `stack shard --materialize` names the `.local.list` it wrote for
    // each unit; the build runs those.
    let local: Option<BTreeSet<&str>> = match &v["materialized"] {
        serde_json::Value::Null => None,
        m => Some(
            m["lists"]
                .as_array()
                .and_then(|a| a.iter().map(serde_json::Value::as_str).collect())
                .ok_or_else(|| {
                    Fail::new(
                        exit::FAILED,
                        format!(
                            "{}: materialized.lists must be an array of file names",
                            plan_path.display()
                        ),
                    )
                })?,
        ),
    };
    let read = |file: &str| -> Result<Vec<ListLine>, Fail> {
        let path = shard_list_path(dir, file)?;
        let list = crate::util::read_text_file(&path)
            .map_err(|e| Fail::new(exit::FAILED, format!("cannot read {}: {e}", path.display())))?;
        parse_list(&list)
    };
    let mut units = Vec::new();
    let mut add = |name: String,
                   kind: UnitKind,
                   role: Role,
                   entry: &serde_json::Value|
     -> Result<(), Fail> {
        let Some(file) = entry["file"].as_str() else {
            return Ok(());
        };
        let lines = read(file)?;
        if lines.is_empty() {
            return Ok(());
        }
        let waves = parse_unit_waves(&plan_path, &name, &entry["waves"], lines.len())?;
        let exec_lines = match &local {
            None => None,
            Some(lists) => {
                let name = format!("{}.local.list", file.strip_suffix(".list").unwrap_or(file));
                if !lists.contains(name.as_str()) {
                    return Err(Fail::new(
                        exit::FAILED,
                        format!(
                            "{}: materialized.lists has no {name} for {file}",
                            plan_path.display()
                        ),
                    ));
                }
                let exec = read(&name)?;
                let same = exec.len() == lines.len()
                    && exec
                        .iter()
                        .zip(&lines)
                        .all(|(e, l)| stem(&e.easyconfig) == stem(&l.easyconfig));
                if !same {
                    return Err(Fail::new(
                        exit::FAILED,
                        format!(
                            "{}: {name} does not have the lines of {file}, one easyconfig for each, in order",
                            plan_path.display()
                        ),
                    ));
                }
                Some(exec)
            }
        };
        units.push(Unit {
            name,
            kind,
            role,
            lines,
            footprint: entry["inode_footprint"].as_u64(),
            exec_lines,
            waves,
        });
        Ok(())
    };
    add(
        "cpu-prerequisites".into(),
        UnitKind::CpuPrerequisites,
        Role::Cpu,
        &v["cpu_prerequisites"],
    )?;
    add(
        "prelude".into(),
        UnitKind::Prelude,
        Role::Build,
        &v["prelude"],
    )?;
    if let Some(shards) = v["shards"].as_array() {
        for (i, s) in shards.iter().enumerate() {
            if !s["file"].is_string() {
                return Err(Fail::new(
                    exit::FAILED,
                    format!("{}: shards[{i}].file must be a string", plan_path.display()),
                ));
            }
            let name = s["name"]
                .as_str()
                .map(str::to_string)
                .unwrap_or_else(|| format!("shard-{:02}", i + 1));
            // The name becomes part of a log file name, `admission-<name>.N.log`.
            if !is_one_name(&name) {
                return Err(Fail::new(
                    exit::FAILED,
                    format!(
                        "{}: shards[{i}].name `{name}` is not one file name",
                        plan_path.display()
                    ),
                ));
            }
            add(name, UnitKind::Shard, Role::Build, s)?;
        }
    }
    if units.is_empty() {
        return Err(Fail::new(
            exit::FAILED,
            format!("{} contains no build units", plan_path.display()),
        ));
    }
    let mut names = BTreeSet::new();
    for unit in &units {
        if !names.insert(&unit.name) {
            return Err(Fail::new(
                exit::FAILED,
                format!(
                    "{} contains duplicate unit name `{}`",
                    plan_path.display(),
                    unit.name
                ),
            ));
        }
    }
    Ok(units)
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod read_tests {
    use super::{chain_hooks, push_eb_line, read_units};

    #[test]
    fn hooks_chain_replaces_the_line_hooks_and_returns_them() {
        let (o, f) = chain_hooks(
            vec![
                "--rebuild".into(),
                "--hooks=hooks/a.py".into(),
                "--hooks".into(),
                "hooks/b.py".into(),
            ],
            "/c/chain.py",
        );
        assert_eq!(o, ["--rebuild", "--hooks=/c/chain.py"]);
        assert_eq!(f.as_deref(), Some("hooks/b.py"));
        let (o, f) = chain_hooks(vec![], "/c/chain.py");
        assert_eq!(o, ["--hooks=/c/chain.py"]);
        assert!(f.is_none());
    }

    #[test]
    fn easybuild_operand_order_changes_only_for_a_leading_dash() {
        let mut ordinary = vec!["eb".to_string()];
        push_eb_line(&mut ordinary, "Foo-1.0.eb", vec!["--rebuild".into()]);
        assert_eq!(
            ordinary,
            ["eb", "Foo-1.0.eb", "--rebuild"],
            "ordinary argv bytes and order stay unchanged"
        );

        let mut staged = vec!["eb-staged-rebuild".into(), "run".into(), "--".into()];
        push_eb_line(&mut staged, "-Foo-1.0.eb", vec!["--rebuild".into()]);
        assert_eq!(
            staged,
            [
                "eb-staged-rebuild",
                "run",
                "--",
                "--rebuild",
                "--",
                "-Foo-1.0.eb"
            ]
        );
    }

    #[test]
    fn a_shard_name_is_one_file_name() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("one.list"), "Foo-1.0.eb\n").unwrap();
        for name in ["../../escape", "/abs", "a/b", "..", ".", "", "a\\\\b"] {
            std::fs::write(
                root.path().join("plan.json"),
                format!(r#"{{"shards":[{{"name":"{name}","file":"one.list"}}]}}"#),
            )
            .unwrap();
            let err = read_units(root.path()).unwrap_err();
            assert!(
                err.msg.contains("shards[0].name") && err.msg.contains("is not one file name"),
                "{name}: {}",
                err.msg
            );
        }
        std::fs::write(
            root.path().join("plan.json"),
            r#"{"shards":[{"name":"gpu.a-01","file":"one.list"}]}"#,
        )
        .unwrap();
        assert_eq!(read_units(root.path()).unwrap()[0].name, "gpu.a-01");
    }

    #[test]
    fn a_shard_plan_cannot_name_a_file_outside_its_directory() {
        let root = tempfile::tempdir().unwrap();
        let shard = root.path().join("out");
        std::fs::create_dir(&shard).unwrap();
        std::fs::write(root.path().join("secret.list"), "Secret-1.0.eb\n").unwrap();
        std::fs::write(shard.join("local.list"), "Foo-1.0.eb\n").unwrap();

        std::fs::write(
            shard.join("plan.json"),
            r#"{"shards":[{"name":"s","file":"../secret.list"}]}"#,
        )
        .unwrap();
        let err = read_units(&shard).unwrap_err();
        assert!(err.msg.contains("not a file name"), "{}", err.msg);

        let abs = root.path().join("secret.list");
        std::fs::write(
            shard.join("plan.json"),
            format!(
                r#"{{"shards":[{{"name":"s","file":"{}"}}]}}"#,
                abs.display()
            ),
        )
        .unwrap();
        assert!(read_units(&shard).is_err());

        std::fs::write(
            shard.join("plan.json"),
            r#"{"shards":[{"name":"s","file":"local.list","inode_footprint":3}]}"#,
        )
        .unwrap();
        let units = read_units(&shard).unwrap();
        assert_eq!(units.len(), 1);
        assert_eq!(units[0].lines[0].easyconfig, "Foo-1.0.eb");
        assert_eq!(units[0].footprint, Some(3));
    }

    #[test]
    fn a_materialized_shard_plan_runs_the_local_lists() {
        let root = tempfile::tempdir().unwrap();
        let d = root.path();
        std::fs::write(
            d.join("one.list"),
            "Foo-1.0.eb --from-commit=abc --rebuild\nBar-2.0.eb\n",
        )
        .unwrap();
        std::fs::write(
            d.join("one.local.list"),
            "/s/sources/v1/abc/Foo-1.0.eb --rebuild --robot-paths=/r:/s/sources/v1/abc\nBar-2.0.eb\n",
        )
        .unwrap();
        let plan = |lists: &str| {
            std::fs::write(
                d.join("plan.json"),
                format!(
                    r#"{{"shards":[{{"name":"one","file":"one.list"}}],"materialized":{{"lists":{lists}}}}}"#
                ),
            )
            .unwrap();
        };
        plan(r#"["one.local.list"]"#);
        let units = read_units(d).unwrap();
        let u = &units[0];
        assert_eq!(u.lines[0].easyconfig, "Foo-1.0.eb");
        assert_eq!(u.lines[0].args, ["--from-commit=abc", "--rebuild"]);
        assert_eq!(u.exec_line(0).easyconfig, "/s/sources/v1/abc/Foo-1.0.eb");
        assert_eq!(
            u.exec_line(0).args,
            ["--rebuild", "--robot-paths=/r:/s/sources/v1/abc"]
        );
        assert_eq!(u.exec_line(1).easyconfig, "Bar-2.0.eb");

        plan("[]");
        let err = read_units(d).unwrap_err();
        assert!(err.msg.contains("has no one.local.list"), "{}", err.msg);

        plan(r#"["one.local.list"]"#);
        std::fs::write(d.join("one.local.list"), "Bar-2.0.eb\nFoo-1.0.eb\n").unwrap();
        let err = read_units(d).unwrap_err();
        assert!(err.msg.contains("does not have the lines"), "{}", err.msg);

        // Without `materialized` the verbatim list runs.
        std::fs::write(
            d.join("plan.json"),
            r#"{"shards":[{"name":"one","file":"one.list"}]}"#,
        )
        .unwrap();
        let units = read_units(d).unwrap();
        assert_eq!(units[0].exec_line(0).easyconfig, "Foo-1.0.eb");
    }

    #[test]
    fn a_shard_plan_cannot_silently_drop_a_shard_without_a_file() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("one.list"), "Foo-1.0.eb\n").unwrap();
        std::fs::write(
            root.path().join("plan.json"),
            r#"{"shards":[{"name":"one","file":"one.list"},{"name":"two"}]}"#,
        )
        .unwrap();

        let error = read_units(root.path()).unwrap_err();
        assert!(error.msg.contains("shards[1].file"), "{}", error.msg);
    }

    #[test]
    fn a_shard_plan_cannot_silently_drop_units_of_the_wrong_shape() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("one.list"), "Foo-1.0.eb\n").unwrap();
        for (plan, key) in [
            (
                r#"{"prelude":{"file":"one.list"},"shards":{"name":"two","file":"one.list"}}"#,
                "shards must be an array",
            ),
            (
                r#"{"prelude":"one.list","shards":[{"name":"one","file":"one.list"}]}"#,
                "prelude must be an object",
            ),
            (
                r#"{"cpu_prerequisites":["one.list"],"shards":[{"name":"one","file":"one.list"}]}"#,
                "cpu_prerequisites must be an object",
            ),
        ] {
            std::fs::write(root.path().join("plan.json"), plan).unwrap();
            let error = read_units(root.path()).unwrap_err();
            assert!(error.msg.contains(key), "{plan}: {}", error.msg);
        }

        std::fs::write(root.path().join("plan.json"), "{").unwrap();
        let error = read_units(root.path()).unwrap_err();
        assert!(
            error
                .msg
                .contains("eb-stack stack shard wrote invalid JSON"),
            "{}",
            error.msg
        );
    }

    #[test]
    fn a_shard_plan_cannot_reuse_a_unit_name() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("one.list"), "Foo-1.0.eb\n").unwrap();
        std::fs::write(root.path().join("two.list"), "Bar-2.0.eb\n").unwrap();
        std::fs::write(
            root.path().join("plan.json"),
            r#"{"shards":[{"name":"same","file":"one.list"},{"name":"same","file":"two.list"}]}"#,
        )
        .unwrap();

        let error = read_units(root.path()).unwrap_err();
        assert!(
            error.msg.contains("duplicate unit name `same`"),
            "{}",
            error.msg
        );
    }
}

#[cfg(test)]
mod list_policy_tests {
    use super::{build_plan, line_refusal, written_refusal, Planner};
    use crate::resolve::{Role, Scope};
    use crate::schema::ListPolicy;
    use crate::site;
    use crate::util::{self, ListLine};

    fn policy(options: Option<&[&str]>, trees: Option<&[&str]>) -> ListPolicy {
        let owned = |v: &[&str]| v.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();
        ListPolicy {
            allowed_options: options.map(owned),
            refuse_written: Vec::new(),
            easyconfig_trees: trees.map(owned),
            require_module: false,
        }
    }

    #[test]
    fn a_force_written_in_the_list_is_refused() {
        let mut p = policy(REBUILD, None);
        assert_eq!(written_refusal(&p, &line("Foo-1.0.eb -f")), None);
        p.refuse_written = vec!["-f".into(), "--force".into()];
        for (text, name) in [
            ("Foo-1.0.eb -f", "-f"),
            ("Foo-1.0.eb --rebuild --force", "--force"),
            ("Foo-1.0.eb --force=1", "--force"),
        ] {
            let why = written_refusal(&p, &line(text)).expect(text);
            assert!(
                why.contains(&format!("`{name}` is written in the list")),
                "{why}"
            );
            assert!(
                why.starts_with(&format!("build list line `{text}`")),
                "{why}"
            );
        }
        for text in [
            "Foo-1.0.eb --rebuild",
            "Foo-f-1.0.eb",
            "Foo-1.0.eb --forced",
        ] {
            assert_eq!(written_refusal(&p, &line(text)), None, "{text}");
        }
    }

    fn line(text: &str) -> ListLine {
        util::parse_list(text).unwrap().remove(0)
    }

    const REBUILD: Option<&[&str]> = Some(&["--rebuild", "-f", "--force", "--robot"]);

    #[test]
    fn a_line_of_allowed_options_passes() {
        let p = policy(REBUILD, None);
        for text in [
            "Foo-1.0.eb",
            "Foo-1.0.eb --rebuild",
            "Foo-1.0.eb -f --force",
            "Foo-1.0.eb --robot=/opt/site/easyconfigs --rebuild",
            "/any/where/Foo-1.0.eb --rebuild",
        ] {
            assert_eq!(line_refusal(&p, &line(text)), None, "{text}");
        }
    }

    #[test]
    fn an_option_outside_the_list_is_refused_by_name_with_its_line() {
        let p = policy(REBUILD, None);
        assert_eq!(
            line_refusal(&p, &line("Foo-1.0.eb --rebuild --hooks=x")).as_deref(),
            Some("build list line `Foo-1.0.eb --rebuild --hooks=x`: option `--hooks` is not in list.allowed_options")
        );
        for (text, name) in [
            (
                "Foo-1.0.eb --include-easyblocks=/tmp/e.py",
                "--include-easyblocks",
            ),
            ("Foo-1.0.eb --installpath=/tmp/i", "--installpath"),
            ("Foo-1.0.eb --dry-run", "--dry-run"),
            ("Foo-1.0.eb --stop=fetch", "--stop"),
            ("Foo-1.0.eb --module-only", "--module-only"),
            ("Foo-1.0.eb --ignore-checksums", "--ignore-checksums"),
            ("Foo-1.0.eb -D", "-D"),
            ("Foo-1.0.eb --", "--"),
            ("Foo-1.0.eb -", "-"),
        ] {
            let why = line_refusal(&p, &line(text)).unwrap_or_else(|| panic!("{text} passed"));
            assert!(
                why.ends_with(&format!("option `{name}` is not in list.allowed_options")),
                "{text}: {why}"
            );
        }
        let none = policy(Some(&[]), None);
        assert!(line_refusal(&none, &line("Foo-1.0.eb --rebuild")).is_some());
        assert_eq!(line_refusal(&none, &line("Foo-1.0.eb")), None);
    }

    #[test]
    fn the_separate_argument_form_is_refused_whatever_follows() {
        let p = policy(REBUILD, None);
        // `--robot` is allowed, and its value has to be attached.
        let why = line_refusal(&p, &line("Foo-1.0.eb --robot /opt/site/easyconfigs")).unwrap();
        assert!(
            why.contains("`/opt/site/easyconfigs` follows the easyconfig and is not an option")
                && why.contains("NAME=VALUE"),
            "{why}"
        );
        // After an option without a value, the word would be another easyconfig.
        let why = line_refusal(&p, &line("Foo-1.0.eb --rebuild /tmp/evil.eb")).unwrap();
        assert!(
            why.contains("`/tmp/evil.eb` follows the easyconfig"),
            "{why}"
        );
        // A value that looks like an option is checked as the option it is.
        let why = line_refusal(&p, &line("Foo-1.0.eb --robot --hooks=x")).unwrap();
        assert!(
            why.ends_with("option `--hooks` is not in list.allowed_options"),
            "{why}"
        );
        // Attached, it is the value of the allowed option and no option.
        assert_eq!(
            line_refusal(&p, &line("Foo-1.0.eb --robot=--hooks=x")),
            None
        );
        // An option in the place of the easyconfig is not an operand.
        let why = line_refusal(&p, &line("--rebuild Foo-1.0.eb")).unwrap();
        assert!(
            why.contains("the first word is the easyconfig, and `--rebuild` is an option"),
            "{why}"
        );
    }

    #[test]
    fn a_prefix_of_an_allowed_option_is_another_name() {
        let hooks = policy(Some(&["--hooks", "--rebuild", "-f"]), None);
        assert_eq!(line_refusal(&hooks, &line("Foo-1.0.eb --hooks=x")), None);
        for (text, name) in [
            // EasyBuild completes each of these to an option the list holds.
            ("Foo-1.0.eb --hook=x", "--hook"),
            ("Foo-1.0.eb --hoo=x", "--hoo"),
            ("Foo-1.0.eb --rebuil", "--rebuil"),
            ("Foo-1.0.eb --reb", "--reb"),
            // A longer name, a cluster and an attached short value do not match either.
            ("Foo-1.0.eb --rebuild-all", "--rebuild-all"),
            ("Foo-1.0.eb --hooksx=y", "--hooksx"),
            ("Foo-1.0.eb -fD", "-fD"),
            ("Foo-1.0.eb -f=x", "-f=x"),
            ("Foo-1.0.eb --Rebuild", "--Rebuild"),
        ] {
            let why = line_refusal(&hooks, &line(text)).unwrap_or_else(|| panic!("{text} passed"));
            assert!(
                why.ends_with(&format!("option `{name}` is not in list.allowed_options")),
                "{text}: {why}"
            );
        }
        // The list names `--rebuild` only: `--hooks` does not pass by any spelling.
        let rebuild = policy(Some(&["--rebuild"]), None);
        for text in [
            "Foo-1.0.eb --hooks=x",
            "Foo-1.0.eb --hook=x",
            "Foo-1.0.eb --hooks x",
        ] {
            assert!(line_refusal(&rebuild, &line(text)).is_some(), "{text}");
        }
    }

    #[test]
    fn easystack_options_meet_the_same_list() {
        let p = policy(Some(&["--rebuild", "--from-pr"]), None);
        let ok = crate::easystack::parse(
            "easyconfigs:\n  - Foo-1.0.eb:\n      options:\n        rebuild: true\n        from-pr: 123\n  - Bar-2.0.eb\n",
        )
        .unwrap();
        assert_eq!(ok[0].args, ["--from-pr=123", "--rebuild"]);
        for l in &ok {
            assert_eq!(line_refusal(&p, l), None, "{}", l.raw);
        }
        let bad = crate::easystack::parse(
            "easyconfigs:\n  - Foo-1.0.eb:\n      options:\n        hooks: /tmp/h.py\n        rebuild: true\n",
        )
        .unwrap();
        assert_eq!(
            line_refusal(&p, &bad[0]).as_deref(),
            Some("build list line `Foo-1.0.eb --hooks=/tmp/h.py --rebuild`: option `--hooks` is not in list.allowed_options")
        );
        let disabled = crate::easystack::parse(
            "easyconfigs:\n  - Foo-1.0.eb:\n      options:\n        rebuild: false\n",
        )
        .unwrap();
        let why = line_refusal(&p, &disabled[0]).unwrap();
        assert!(
            why.ends_with("option `--disable-rebuild` is not in list.allowed_options"),
            "{why}"
        );
    }

    #[test]
    fn an_easyconfig_is_a_file_name_or_a_path_under_a_tree() {
        let p = policy(None, Some(&["/opt/site/easyconfigs", "/srv/repo/"]));
        for text in [
            "Foo-1.0.eb",
            "/opt/site/easyconfigs/f/Foo/Foo-1.0.eb",
            "/srv/repo/Foo-1.0.eb",
            // The options of the line are not this key's business.
            "Foo-1.0.eb --hooks=x",
        ] {
            assert_eq!(line_refusal(&p, &line(text)), None, "{text}");
        }
        for text in [
            "/tmp/Foo-1.0.eb",
            "/opt/site/easyconfigs-other/Foo-1.0.eb",
            "/opt/site/easyconfigs/../../../tmp/Foo-1.0.eb",
            "sub/Foo-1.0.eb",
            "./Foo-1.0.eb",
            "../Foo-1.0.eb",
            "..",
            "-Foo-1.0.eb",
        ] {
            let why = line_refusal(&p, &line(text)).unwrap_or_else(|| panic!("{text} passed"));
            assert!(
                why.ends_with("is neither a file name nor a path under list.easyconfig_trees"),
                "{text}: {why}"
            );
        }
        let names = policy(None, Some(&[]));
        assert_eq!(line_refusal(&names, &line("Foo-1.0.eb")), None);
        assert!(line_refusal(&names, &line("/opt/site/easyconfigs/Foo-1.0.eb")).is_some());
    }

    fn site_text(list_table: &str) -> String {
        format!(
            r#"
schema_version = 1
kind = "site"
[site]
name = "example"
[scheduler]
kind = "local"
[[targets]]
name = "zen4"
default = true
[targets.select]
option = "--only"
value = "zen4"
strip = true
[filesystems]
scratch = "/tmp/scratch"
tmp = "/tmp/scratch/tmp"
build_path = "/tmp/scratch/build"
install_root = "/tmp/site"
log_root = "/tmp/logs"
[logs]
keep_failed = true
{list_table}"#
        )
    }

    fn plan(list_table: &str, list: &str) -> Result<super::Plan, crate::exit::Fail> {
        let site = site::parse(&site_text(list_table)).unwrap();
        let target = site.target("zen4").unwrap();
        let scope = Scope {
            site: &site,
            site_file: None,
            target,
            build_type: Some("production"),
            run_id: "r".into(),
            log_stamp: "20261117_140000".into(),
        };
        let planner = Planner::new(scope, "zen4.list".into());
        let lines = util::parse_list(list).unwrap();
        build_plan(&planner, &lines, None)
    }

    fn build_argv(plan: &super::Plan) -> Vec<Vec<String>> {
        plan.phases
            .iter()
            .filter(|ph| ph.name == "build")
            .flat_map(|ph| &ph.commands)
            .filter(|c| c.name.starts_with("build:"))
            .map(|c| c.argv.clone())
            .collect()
    }

    const LIST: &str =
        "Foo-1.0.eb --rebuild --hooks=/tmp/h.py --only=zen4\n/tmp/Bar-2.0.eb --robot /tmp\n";

    #[test]
    fn without_the_table_a_plan_passes_every_word_to_eb() {
        let plan = plan("", LIST).unwrap();
        let argv = build_argv(&plan);
        assert_eq!(argv.len(), 2);
        assert!(
            argv[0].ends_with(&[
                "eb".to_string(),
                "Foo-1.0.eb".into(),
                "--rebuild".into(),
                "--hooks=/tmp/h.py".into(),
                "--tmp-logdir=/tmp/logs/20261117_140000/zen4/easybuild-logs/Foo-1.0".into(),
            ]),
            "{:?}",
            argv[0]
        );
        assert!(
            argv[1][..argv[1].len() - 1].ends_with(&[
                "eb".to_string(),
                "/tmp/Bar-2.0.eb".into(),
                "--robot".into(),
                "/tmp".into(),
            ]),
            "{:?}",
            argv[1]
        );
    }

    #[test]
    fn a_plan_refuses_the_first_line_the_table_does_not_accept() {
        let err = plan("[list]\nallowed_options = [\"--rebuild\"]\n", LIST).unwrap_err();
        assert_eq!(err.code, crate::exit::REFUSED, "{}", err.msg);
        assert_eq!(
            err.msg,
            "build list line `Foo-1.0.eb --rebuild --hooks=/tmp/h.py`: option `--hooks` is not in list.allowed_options"
        );
        let err = plan(
            "[list]\neasyconfig_trees = [\"/opt/site/easyconfigs\"]\n",
            LIST,
        )
        .unwrap_err();
        assert_eq!(err.code, crate::exit::REFUSED, "{}", err.msg);
        assert!(
            err.msg
                .contains("easyconfig `/tmp/Bar-2.0.eb` is neither a file name"),
            "{}",
            err.msg
        );
    }

    #[test]
    fn what_the_pipeline_adds_or_strips_is_not_checked() {
        // `--only` is the stripped selector and `--tmp-logdir` comes from
        // `logs.keep_failed`: neither is in the list, and both lines plan.
        let plan = plan(
            "[list]\nallowed_options = [\"--rebuild\"]\neasyconfig_trees = []\n",
            "Foo-1.0.eb --rebuild --only=zen4\nBar-2.0.eb --only zen4\n",
        )
        .unwrap();
        let argv = build_argv(&plan);
        assert_eq!(argv.len(), 2);
        assert!(
            argv[0].iter().any(|a| a.starts_with("--tmp-logdir=")),
            "{:?}",
            argv[0]
        );
        assert!(
            !argv.iter().flatten().any(|a| a.contains("--only")),
            "{argv:?}"
        );
    }

    #[test]
    fn a_required_module_is_looked_for_where_a_staged_rebuild_looks() {
        let root = tempfile::tempdir().unwrap();
        let text =
            |table: &str| site_text(table).replace("/tmp/site", &root.path().display().to_string());
        let foo = line("Foo-1.0.eb --rebuild");
        let missing = |table: &str, l: &ListLine| {
            let site = site::parse(&text(table)).unwrap();
            let scope = Scope {
                site: &site,
                site_file: None,
                target: site.target("zen4").unwrap(),
                build_type: Some("production"),
                run_id: "r".into(),
                log_stamp: "20261117_140000".into(),
            };
            Planner::new(scope, "zen4.list".into()).missing_module(l)
        };
        // Absent, or false, nothing is asked of a line that exited 0.
        assert_eq!(missing("", &foo), None);
        assert_eq!(missing("[list]\nrequire_module = false\n", &foo), None);

        let on = "[list]\nrequire_module = true\n";
        assert_eq!(
            missing(on, &foo),
            Some(format!(
                "exited 0 and left no module file {}/modules/all/Foo/1.0[.lua], which list.require_module asks for",
                root.path().display()
            ))
        );
        // A name without a version has no module file to find.
        assert!(missing(on, &line("Foo.eb")).is_some());

        let dir = root.path().join("modules/all/Foo");
        std::fs::create_dir_all(&dir).unwrap();
        crate::util::write_atomic(&dir.join("1.0.lua"), b"-- module\n").unwrap();
        assert_eq!(missing(on, &foo), None);
        assert!(missing(on, &line("Bar-2.0.eb")).is_some());
    }

    #[test]
    fn a_command_is_not_built_for_a_refused_line() {
        let site = site::parse(&site_text("[list]\nallowed_options = []\n")).unwrap();
        let target = site.target("zen4").unwrap();
        let scope = Scope {
            site: &site,
            site_file: None,
            target,
            build_type: Some("production"),
            run_id: "r".into(),
            log_stamp: "20261117_140000".into(),
        };
        let planner = Planner::new(scope, "zen4.list".into());
        let bad = line("Foo-1.0.eb --hooks=x");
        for err in [
            planner
                .build_cmd(Role::Build, &bad, &bad, "Foo-1.0")
                .unwrap_err(),
            planner
                .prefetch_cmd(&bad, "Foo-1.0", Role::Build)
                .unwrap_err(),
        ] {
            assert_eq!(err.code, crate::exit::REFUSED, "{}", err.msg);
            assert!(err.msg.contains("option `--hooks`"), "{}", err.msg);
        }
        assert!(planner
            .build_cmd(
                Role::Build,
                &line("Foo-1.0.eb"),
                &line("Foo-1.0.eb"),
                "Foo-1.0"
            )
            .is_ok());
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod generation_tests {
    use super::{build_plan, Planner};
    use crate::resolve::Scope;
    use crate::site;
    use crate::util;

    fn site_text(prefix: &str, init: &str, watch: bool) -> String {
        let watch_table = if watch { "[watch]\n" } else { "" };
        format!(
            r#"
schema_version = 1
kind = "site"
[site]
name = "example"
[scheduler]
kind = "local"
[[targets]]
name = "zen4"
site_prefix = "{prefix}"
default = true
[filesystems]
scratch = "/tmp/scratch"
tmp = "/tmp/scratch/tmp"
build_path = "/tmp/scratch/build"
install_root = "/tmp/site"
log_root = "/tmp/logs"
[modules]
init = ["{init}"]
{watch_table}"#
        )
    }

    fn record(prefix: &str, version: &str) {
        let dir = format!("{prefix}/.eb-pipeline-watch");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            format!("{dir}/zen4.json"),
            format!(
                r#"{{
  "schema_version": 1,
  "kind": "watch-state",
  "target": "zen4",
  "installs": {{
    "hiredis/1.2.0-GCCcore-13.2.0": {{
      "easyconfig": "hiredis-1.2.0-GCCcore-13.2.0.eb",
      "how": "built",
      "run": "20261117_090000",
      "recorded_at": "2026-11-17T09:00:00Z",
      "eessi_version": "{version}",
      "software_subdir": "x86_64/amd/zen4",
      "modules_dirs": ["/cvmfs/modules"],
      "deps": {{}}
    }}
  }}
}}"#
            ),
        )
        .unwrap();
    }

    fn plan(prefix: &str, init: &str, watch: bool) -> Result<super::Plan, crate::exit::Fail> {
        let text = site_text(prefix, init, watch);
        let site = site::parse(&text).unwrap();
        let target = site.target("zen4").unwrap();
        let scope = Scope {
            site: &site,
            site_file: None,
            target,
            build_type: Some("production"),
            run_id: "r".into(),
            log_stamp: "20261117_140000".into(),
        };
        let planner = Planner::new(scope, "zen4.list".into());
        let lines = util::parse_list("hiredis-1.2.0-GCCcore-13.2.0.eb\n").unwrap();
        build_plan(&planner, &lines, None)
    }

    #[test]
    fn a_plan_refuses_to_mix_two_eessi_generations() {
        let root = tempfile::tempdir().unwrap();
        let prefix = root.path().to_str().unwrap();
        record(prefix, "2023.06");
        let err = plan(prefix, "EESSI/2025.06", true).unwrap_err();
        assert_eq!(err.code, 78, "{}", err.msg);
        assert!(
            err.msg.contains("loads EESSI 2025.06 in [modules] init"),
            "{}",
            err.msg
        );
        assert!(
            err.msg.contains(
                "1 of 1 recorded installs were built against EESSI 2023.06 x86_64/amd/zen4"
            ),
            "{}",
            err.msg
        );
        assert!(err.msg.contains("roots.txt"), "{}", err.msg);
        assert!(err.msg.contains("watch --adopt"), "{}", err.msg);
    }

    #[test]
    fn a_plan_of_the_recorded_generation_goes_ahead() {
        let root = tempfile::tempdir().unwrap();
        let prefix = root.path().to_str().unwrap();
        record(prefix, "2023.06");
        assert!(plan(prefix, "EESSI/2023.06", true).is_ok());
        // The last EESSI/YYYY.MM in init is the generation, and a month
        // generation_name rejects is not one, so neither refuses.
        assert!(plan(prefix, "EESSI/2025.06\", \"EESSI/2023.06", true).is_ok());
        assert!(plan(prefix, "EESSI/2025.13", true).is_ok());
    }

    #[test]
    fn a_plan_with_no_watch_record_goes_ahead() {
        let root = tempfile::tempdir().unwrap();
        let prefix = root.path().to_str().unwrap();
        assert!(plan(prefix, "EESSI/2025.06", true).is_ok());
        record(prefix, "2023.06");
        assert!(plan(prefix, "EESSI/2025.06", false).is_ok());
    }

    #[test]
    fn the_how_tos_quote_the_refusal() {
        let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("docs/orgmode/howto");
        for name in ["from-eb-stack.org", "staged-rebuilds.org"] {
            let page = std::fs::read_to_string(root.join(name)).unwrap();
            assert!(
                page.contains("loads EESSI VERSION in [modules] init"),
                "{name}"
            );
            assert!(page.contains("watch --adopt"), "{name}");
        }
    }

    #[test]
    fn inventory_cmd_plans_eb_where_emit_when_enabled() {
        let toml = r#"
schema_version = 1
kind = "site"
[site]
name = "cluster"
[site.tools.eb_where]
bin = "/opt/bin/eb-where"
[scheduler]
kind = "local"
[[targets]]
name = "x86_64-zen4"
build_lists = ["software.list"]
default = true
[filesystems]
scratch = "/srv/scratch"
tmp = "/srv/tmp"
build_path = "/srv/build"
install_root = "/srv/sw/zen4"
log_root = "/srv/logs"
[inventory]
enabled = true
out_dir = "/srv/sw/noarch/inventory"
key = "/etc/eb-stack/inventory.pem"
shard = "shard-01"
"#;
        let site = crate::site::parse(toml).expect("parse site with [inventory]");
        assert!(site.inventory_on().is_some());
        let target = site.target("x86_64-zen4").unwrap();
        let scope = Scope {
            site: &site,
            site_file: None,
            target,
            build_type: Some("production"),
            run_id: "run-42".into(),
            log_stamp: "20261215_120000".into(),
        };
        let planner = Planner::new(scope, "software.list".into());
        let cmd = planner.inventory_cmd().unwrap().expect("inventory cmd");
        assert_eq!(cmd.name, "inventory");
        assert_eq!(
            cmd.argv,
            vec![
                "/opt/bin/eb-where",
                "emit",
                "--target",
                "x86_64-zen4",
                "--shard",
                "shard-01",
                "--modules-dir",
                "/srv/sw/zen4/modules/all",
                "--out-dir",
                "/srv/sw/noarch/inventory",
                "--key",
                "/etc/eb-stack/inventory.pem",
            ]
        );
    }
}

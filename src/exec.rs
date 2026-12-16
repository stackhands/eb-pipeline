//! `eb-pipeline exec`: the steps a planned command runs on the node that runs
//! it, before it replaces itself with the command it wraps.
//!
//! A plan is computed on the host that runs eb-pipeline; some decisions need
//! the node a step runs on: whether a module file is there, what a path
//! resolves to there, which directory a Slurm job owns, what a module load
//! does to the environment. Each subcommand makes that decision with system
//! calls, then `execvp`s the command, so the command keeps the process, its
//! environment and its exit status. No shell runs between them.

use std::ffi::{CString, OsStr, OsString};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::fd::AsFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Exit status of a step that could not do its own work, as `sysexits.h`
/// EX_SOFTWARE: the staged-rebuild decision when its mode file or a physical
/// root cannot be written.
pub const SOFTWARE: i32 = 70;
/// Exit status of a refused job directory and of a module load that fails,
/// what the shell wrappers these steps replace exited with.
pub const FAILED: i32 = 1;
/// Exit status when the command cannot be started, as a shell reports it.
pub const NOT_FOUND: i32 = 127;
/// Exit status when the command exists but cannot be executed.
pub const NOT_EXECUTABLE: i32 = 126;

fn say(msg: &str) {
    let _ = writeln!(std::io::stderr(), "eb-pipeline: {msg}");
}

/// Replace this process with `argv`; return only the status to exit with
/// when that fails.
pub fn exec_argv(argv: &[OsString]) -> i32 {
    let Some((prog, rest)) = argv.split_first() else {
        say("exec: no command to run");
        return FAILED;
    };
    let err = Command::new(prog).args(rest).exec();
    say(&format!("cannot run {}: {err}", Path::new(prog).display()));
    match err.kind() {
        std::io::ErrorKind::NotFound => NOT_FOUND,
        _ => NOT_EXECUTABLE,
    }
}

fn os(v: &[String]) -> Vec<OsString> {
    v.iter().map(OsString::from).collect()
}

// ------------------------------------------------------------------ rebuild

/// `path` with every symbolic link of its longest existing directory
/// ancestor resolved, and the components below that ancestor kept as
/// written: what `realpath` gives for a path that does not exist yet.
pub fn physical(path: &Path) -> std::io::Result<PathBuf> {
    let mut base = path.to_path_buf();
    let mut rest: Vec<OsString> = Vec::new();
    while !base.is_dir() {
        match (base.file_name(), base.parent()) {
            (Some(name), Some(parent)) => {
                rest.push(name.to_os_string());
                base = parent.to_path_buf();
            }
            _ => break,
        }
    }
    let mut out = std::fs::canonicalize(if base.as_os_str().is_empty() {
        Path::new(".")
    } else {
        &base
    })?;
    for c in rest.iter().rev() {
        out.push(c);
    }
    Ok(out)
}

/// Options of eb-staged-rebuild whose value is a root that must be the
/// physical path on the node: it refuses a root under a symbolic link.
const ROOT_OPTIONS: [&str; 3] = ["--software", "--modules", "--state-root"];

/// The software and module trees EasyBuild installs into under `var`, as
/// EasyBuild reads them: EASYBUILD_INSTALLPATH_SOFTWARE and
/// EASYBUILD_INSTALLPATH_MODULES, else `software` and `modules` under
/// EASYBUILD_INSTALLPATH. An unset or relative path is refused, not
/// replaced by EasyBuild's default under the home directory.
pub fn easybuild_roots(var: &dyn Fn(&str) -> Option<String>) -> Result<(PathBuf, PathBuf), String> {
    let set = |k: &str| var(k).filter(|v| !v.is_empty());
    let base = set("EASYBUILD_INSTALLPATH");
    let pick = |k: &str, sub: &str| -> Result<PathBuf, String> {
        let p = match (set(k), &base) {
            (Some(v), _) => PathBuf::from(v),
            (None, Some(b)) => Path::new(b).join(sub),
            (None, None) => {
                return Err(format!(
                    "neither {k} nor EASYBUILD_INSTALLPATH is set once the modules are loaded"
                ))
            }
        };
        if p.is_absolute() {
            Ok(p)
        } else {
            Err(format!("{} is not an absolute path", p.display()))
        }
    };
    Ok((
        pick("EASYBUILD_INSTALLPATH_SOFTWARE", "software")?,
        pick("EASYBUILD_INSTALLPATH_MODULES", "modules")?,
    ))
}

/// `exec rebuild`: a staged rebuild when this node has the line's module
/// file (`<module>.lua` or `<module>`), else the plain `eb` line. `staged` is
/// the eb-staged-rebuild argv, `plain` the plain one. The choice is written
/// to `mode_file` before anything runs, `staged` or `plain`.
///
/// With `roots_from_env`, `module` is `Name/version` and the trees are the
/// ones EasyBuild installs into here ([`easybuild_roots`]): the module file
/// is looked for under `<modules>/all`, and the values of `--software` and
/// `--modules` in `staged` are replaced by the two trees. A module such as
/// EESSI-extend sets that path when it loads, per line.
pub fn rebuild(
    module: &Path,
    roots_from_env: bool,
    mode_file: &Path,
    staged: &[String],
    plain: &[String],
) -> i32 {
    let mut roots: Option<(PathBuf, PathBuf)> = None;
    let module = if roots_from_env {
        if module.is_absolute() {
            say(&format!(
                "exec rebuild: --module {} must be Name/version with --roots-from-env",
                module.display()
            ));
            return SOFTWARE;
        }
        match easybuild_roots(&|k| std::env::var(k).ok()) {
            Ok((s, m)) => {
                let base = m.join("all").join(module);
                roots = Some((s, m));
                base
            }
            Err(e) => {
                say(&format!("exec rebuild: {e}"));
                return SOFTWARE;
            }
        }
    } else {
        module.to_path_buf()
    };
    let mut lua = module.as_os_str().to_os_string();
    lua.push(".lua");
    let has_module = Path::new(&lua).is_file() || module.is_file();
    let mode = if has_module { "staged\n" } else { "plain\n" };
    if let Err(e) = crate::util::write_atomic(mode_file, mode.as_bytes()) {
        say(&format!("cannot write {}: {e}", mode_file.display()));
        return SOFTWARE;
    }
    if !has_module {
        return exec_argv(&os(plain));
    }
    let mut argv: Vec<OsString> = Vec::with_capacity(staged.len());
    let mut prev: Option<&str> = None;
    let mut ended = false;
    for a in staged {
        let mut v = OsString::from(a);
        if !ended && prev.is_some_and(|p| ROOT_OPTIONS.contains(&p)) {
            let given = match (&roots, prev) {
                (Some((s, _)), Some("--software")) => s.as_path(),
                (Some((_, m)), Some("--modules")) => m.as_path(),
                _ => Path::new(a),
            };
            match physical(given) {
                Ok(p) => v = p.into_os_string(),
                Err(e) => {
                    say(&format!(
                        "cannot resolve {} on this node: {e}",
                        given.display()
                    ));
                    return SOFTWARE;
                }
            }
        }
        if !ended && a == "--" {
            ended = true;
        }
        prev = Some(a.as_str());
        argv.push(v);
    }
    exec_argv(&argv)
}

// ------------------------------------------------------------------ job-dir

fn job_dir_refused(job: &str, d: &Path, why: &str) -> i32 {
    say(&format!(
        "job {job} has no directory {} that it can write to, which filesystems.job_dir names{why}",
        d.display()
    ));
    FAILED
}

fn writable(p: &Path) -> bool {
    let Ok(c) = CString::new(p.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: a NUL-terminated path and a mode constant.
    unsafe { libc::access(c.as_ptr(), libc::W_OK) == 0 }
}

/// Why `d` is not a directory this job owns and can write to, or None.
fn owned_dir_problem(d: &Path) -> Option<&'static str> {
    match std::fs::symlink_metadata(d) {
        Ok(m) if m.file_type().is_symlink() => Some(": it is a symbolic link"),
        Ok(m) if !m.is_dir() => Some(""),
        // SAFETY: geteuid cannot fail.
        Ok(m) if m.uid() != unsafe { libc::geteuid() } => Some(": another user owns it"),
        Ok(_) if !writable(d) => Some(""),
        Ok(_) => None,
        Err(_) => Some(""),
    }
}

/// The job directory `template` names for `job` and `user`; None when it
/// names `{user}` and the user is not known, rather than an empty name.
fn fill_job_dir(template: &str, job: &str, user: Option<&str>) -> Option<String> {
    let t = template.replace("{job}", job);
    match user {
        Some(u) => Some(t.replace("{user}", u)),
        None if t.contains("{user}") => None,
        None => Some(t),
    }
}

/// `exec job-dir`: replace `{job}` and `{user}` of EB_PIPELINE_JOB_DIR with
/// the Slurm job id and the job's user, refuse a directory that is a link,
/// that another user owns or that the job cannot write to, then replace
/// `{job_dir}` of EASYBUILD_BUILDPATH and EASYBUILD_TMPDIR with it. With
/// `resume`, a requeued job (SLURM_RESTART_COUNT not 0) with
/// EB_PIPELINE_WORKSPACE_REPO set gets `<job_dir>/<repo>.r<count>`.
pub fn job_dir(resume: bool, cmd: &[String]) -> i32 {
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let Some(job) = var("SLURM_JOB_ID") else {
        say("SLURM_JOB_ID is not set, so filesystems.job_dir names no directory");
        return FAILED;
    };
    let template = std::env::var("EB_PIPELINE_JOB_DIR").unwrap_or_default();
    // The job's user is what Slurm tells the job; no user database of the
    // node is read, so a static build and a node without the site's
    // directory service name the same directory.
    let user = var("SLURM_JOB_USER");
    let Some(filled) = fill_job_dir(&template, &job, user.as_deref()) else {
        say(&format!(
            "filesystems.job_dir names {{user}}, and SLURM_JOB_USER does not give the user of job {job}"
        ));
        return FAILED;
    };
    let mut d = PathBuf::from(filled);
    if let Some(why) = owned_dir_problem(&d) {
        return job_dir_refused(&job, &d, why);
    }
    if resume {
        let count = std::env::var("SLURM_RESTART_COUNT").unwrap_or_default();
        if !count.is_empty() && count != "0" {
            if let Some(repo) = var("EB_PIPELINE_WORKSPACE_REPO") {
                d = d.join(format!("{repo}.r{count}"));
                if let Err(e) = std::fs::create_dir_all(&d) {
                    say(&format!(
                        "job {job} cannot create {}, which filesystems.job_dir names for a requeued job: {e}",
                        d.display()
                    ));
                    return FAILED;
                }
                if owned_dir_problem(&d).is_some() {
                    return job_dir_refused(&job, &d, "");
                }
            }
        }
    }
    let dir = d.to_string_lossy().into_owned();
    std::env::set_var("EB_PIPELINE_JOB_DIR", &d);
    for k in ["EASYBUILD_BUILDPATH", "EASYBUILD_TMPDIR"] {
        if let Ok(v) = std::env::var(k) {
            std::env::set_var(k, v.replace("{job_dir}", &dir));
        }
    }
    exec_argv(&os(cmd))
}

// ------------------------------------------------------------------ env-dump, capture

/// `exec log-dir DIR`: create DIR and its parents, and print its physical
/// path, as this node resolves it: a directory under a node-local link
/// resolves differently on each node type.
pub fn log_dir(dir: &Path) -> i32 {
    if !dir.is_absolute() {
        say(&format!("{} is not an absolute path", dir.display()));
        return crate::exit::USAGE;
    }
    if let Err(e) = std::fs::create_dir_all(dir) {
        say(&format!("cannot create {}: {e}", dir.display()));
        return FAILED;
    }
    match std::fs::canonicalize(dir) {
        Ok(p) => {
            let mut line = p.into_os_string().into_vec();
            line.push(b'\n');
            match crate::util::write_stdout_checked(&line) {
                Ok(()) => 0,
                Err(m) => {
                    say(&m);
                    FAILED
                }
            }
        }
        Err(e) => {
            say(&format!("cannot resolve {}: {e}", dir.display()));
            FAILED
        }
    }
}

/// Whether `p` is absolute, at least three levels deep and free of `..`:
/// the shape an install tree must have before anything under it is removed.
fn deep_install_path(p: &Path) -> bool {
    p.is_absolute()
        && p.components()
            .filter(|c| matches!(c, std::path::Component::Normal(_)))
            .count()
            >= 3
        && !p
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
}

/// `exec clean-trees`: empty the module and software install trees,
/// `$EASYBUILD_INSTALLPATH_MODULES` and `$EASYBUILD_INSTALLPATH_SOFTWARE`,
/// before a regression build. Both must be set, absolute and three levels
/// deep, or nothing is removed (78). An absent tree is skipped. Entries whose
/// name starts with a dot stay, as they did under the shell glob this
/// replaces; links are removed, never followed.
pub fn clean_trees() -> i32 {
    let mut trees = Vec::new();
    for var in [
        "EASYBUILD_INSTALLPATH_MODULES",
        "EASYBUILD_INSTALLPATH_SOFTWARE",
    ] {
        let Some(v) = std::env::var_os(var).filter(|v| !v.is_empty()) else {
            say(&format!("{var} is not set, so no install tree is named"));
            return crate::exit::REFUSED;
        };
        let tree = PathBuf::from(v);
        if !deep_install_path(&tree) {
            say(&format!(
                "refusing to clean {}: not an absolute path three levels deep",
                tree.display()
            ));
            return crate::exit::REFUSED;
        }
        trees.push(tree);
    }
    for tree in trees {
        let entries = match std::fs::read_dir(&tree) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => {
                say(&format!("cannot read {}: {e}", tree.display()));
                return FAILED;
            }
            Ok(it) => it,
        };
        say(&format!("cleaning {}/*", tree.display()));
        for entry in entries {
            let entry = match entry {
                Ok(e) => e,
                Err(e) => {
                    say(&format!("cannot read {}: {e}", tree.display()));
                    return FAILED;
                }
            };
            if entry.file_name().as_encoded_bytes().starts_with(b".") {
                continue;
            }
            let path = entry.path();
            let removed = match entry.file_type() {
                Ok(ft) if ft.is_dir() => std::fs::remove_dir_all(&path),
                Ok(_) => std::fs::remove_file(&path),
                Err(e) => Err(e),
            };
            if let Err(e) = removed {
                say(&format!("cannot remove {}: {e}", path.display()));
                return FAILED;
            }
        }
    }
    0
}

/// The build jobs whose locks `exec clear-locks` must not take: squeue by
/// absolute path, and the names the site gives the build jobs of this target.
pub struct BuildJobs<'a> {
    /// Absolute path of Slurm's squeue.
    pub squeue: &'a Path,
    /// Names of the build jobs that may hold a lock, as
    /// `scheduler.job_name_template` renders them for this target.
    pub names: &'a [String],
}

/// The job states in which processes of a job may still run on a node and so
/// hold a lock: a pending job has started nothing, and a job in a final state
/// has no processes left.
const HOLDING_STATES: &str = "RUNNING,SUSPENDED,STOPPED,COMPLETING";

/// `exec clear-locks`: remove the EasyBuild installation locks an earlier
/// run left, the `*.lock` entries of `$EASYBUILD_INSTALLPATH_SOFTWARE/.locks`.
/// The software path has to be absolute and three levels deep; links in the
/// locks tree are removed, never followed. Absent, there is nothing to do.
///
/// With `site_prefix`, the per-target software trees under
/// `SITE_PREFIX/versions/*/software/linux` are cleared too: EESSI-extend
/// installs there, so EasyBuild's locks are there.
///
/// Only entries whose name ends in `.lock` go; anything else in `.locks` (a
/// lock moved aside as `NAME.lock.stale-JOB`, `.retained-JOB` or
/// `.quarantined-N`) stays.
///
/// EasyBuild's lock is an empty directory made with mkdir, which names no
/// owner, and a build killed with SIGKILL leaves it. So which job holds a lock
/// is never known, and a lock is removed only when no job can hold it: when
/// `squeue --all -h -u UID -t RUNNING,SUSPENDED,STOPPED,COMPLETING -o %i:%j`,
/// for the user running this step, lists no job named one of `jobs.names`
/// other than the job this step runs in. If it lists one, every lock stays,
/// each is named with that job, and the step still exits 0. If squeue cannot
/// be asked, the locks stay too and the step exits 0. squeue is not asked
/// when there is no lock.
pub fn clear_locks(site_prefix: Option<&Path>, jobs: &BuildJobs<'_>) -> i32 {
    let Some(sw) = std::env::var_os("EASYBUILD_INSTALLPATH_SOFTWARE").filter(|v| !v.is_empty())
    else {
        say("EASYBUILD_INSTALLPATH_SOFTWARE is not set, so no locks directory is named");
        return crate::exit::REFUSED;
    };
    let sw = PathBuf::from(sw);
    if !deep_install_path(&sw) {
        say(&format!(
            "refusing to clean {}/.locks: not under an absolute software path three levels deep",
            sw.display()
        ));
        return crate::exit::REFUSED;
    }
    if let Some(p) = site_prefix {
        if !deep_install_path(p) {
            say(&format!(
                "refusing to clean under {}: not an absolute path three levels deep",
                p.display()
            ));
            return crate::exit::REFUSED;
        }
    }
    if !jobs.squeue.is_absolute() {
        say(&format!(
            "refusing to clean locks: squeue {} is not an absolute path",
            jobs.squeue.display()
        ));
        return crate::exit::REFUSED;
    }
    let mut status = 0;
    let mut dirs = Vec::new();
    let top = sw.join(".locks");
    match std::fs::symlink_metadata(&top) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => {
            say(&format!("cannot read {}: {e}", top.display()));
            status = FAILED;
        }
        Ok(m) if !m.is_dir() => {
            say(&format!("{} is not a directory; left alone", top.display()));
            status = crate::exit::REFUSED;
        }
        Ok(_) => dirs.push(top),
    }
    if let Some(p) = site_prefix {
        versioned_locks_dirs(p, &mut dirs);
    }
    let mut locks = Vec::new();
    for d in &dirs {
        if !lock_entries(d, &mut locks) && status == 0 {
            status = FAILED;
        }
    }
    if locks.is_empty() {
        return status;
    }
    let live = match live_build_jobs(jobs) {
        Ok(live) => live,
        Err(m) => {
            say(&format!(
                "cannot tell whether a build job holds the locks ({m}); left in place:"
            ));
            for (path, _) in &locks {
                say(&format!("kept {}", path.display()));
            }
            return status;
        }
    };
    if let Some((id, name)) = live.first() {
        let holder = format!("build job {id} ({name})");
        for (other, other_name) in &live[1..] {
            say(&format!("build job {other} ({other_name}) is alive too"));
        }
        for (path, _) in &locks {
            say(&format!(
                "kept {}: {holder} is alive and may hold it",
                path.display()
            ));
        }
        return status;
    }
    for (path, dir) in &locks {
        let removed = if *dir {
            std::fs::remove_dir_all(path)
        } else {
            std::fs::remove_file(path)
        };
        match removed {
            Ok(()) => say(&format!("removed {}", path.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                say(&format!("cannot remove {}: {e}", path.display()));
                if status == 0 {
                    status = FAILED;
                }
            }
        }
    }
    status
}

/// The jobs of this user that squeue lists in a state that may hold a lock and
/// whose name is one of `jobs.names`, as `(id, name)`; the job this step runs
/// in is not one of them.
fn live_build_jobs(jobs: &BuildJobs<'_>) -> Result<Vec<(String, String)>, String> {
    // SAFETY: getuid has no preconditions and cannot fail.
    let uid = unsafe { libc::getuid() };
    let out = Command::new(jobs.squeue)
        .args(["--all", "-h", "-u", &uid.to_string(), "-t", HOLDING_STATES])
        .args(["-o", "%i:%j"])
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run {}: {e}", jobs.squeue.display()))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!(
            "{} exited with {}: {}",
            jobs.squeue.display(),
            out.status,
            err.trim()
        ));
    }
    let own = std::env::var("SLURM_JOB_ID").ok();
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.trim().split_once(':'))
        .filter(|(id, name)| Some(*id) != own.as_deref() && jobs.names.iter().any(|n| n == name))
        .map(|(id, name)| (id.to_string(), name.to_string()))
        .collect())
}

/// Directories the walk to the per-target software trees never enters:
/// the trees themselves are not walked, only their `.locks` is read.
const NOT_WALKED: [&str; 3] = ["software", "modules", "reprod"];

/// The walk is bounded: `linux/x86_64/amd/zen4/accel/nvidia/cc90/software`
/// is six levels below `linux`.
const VERSIONED_DEPTH: usize = 7;

/// Push every `.locks` of a software tree under
/// `SITE_PREFIX/versions/*/software/linux` onto `dirs`. Links are never
/// followed.
fn versioned_locks_dirs(prefix: &Path, dirs: &mut Vec<PathBuf>) {
    let versions = prefix.join("versions");
    let Ok(rd) = std::fs::read_dir(&versions) else {
        return;
    };
    for v in rd.flatten() {
        if v.file_type().is_ok_and(|t| t.is_dir()) {
            let linux = v.path().join("software/linux");
            if real_dir(&linux) {
                walk_versioned(&linux, 0, dirs);
            }
        }
    }
}

fn real_dir(p: &Path) -> bool {
    std::fs::symlink_metadata(p).is_ok_and(|m| m.is_dir())
}

fn walk_versioned(dir: &Path, depth: usize, dirs: &mut Vec<PathBuf>) {
    if depth >= VERSIONED_DEPTH {
        return;
    }
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    for e in rd.flatten() {
        let name = e.file_name();
        let name = name.to_string_lossy();
        if name.starts_with('.') || !e.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        if name == "software" {
            let locks = e.path().join(".locks");
            if real_dir(&locks) {
                dirs.push(locks);
            }
        }
        if !NOT_WALKED.contains(&name.as_ref()) {
            walk_versioned(&e.path(), depth + 1, dirs);
        }
    }
}

/// Push the entries of one `.locks` whose name ends in `.lock` onto `locks`,
/// each with whether it is a directory (a link is not); false when the
/// directory cannot be read.
fn lock_entries(dir: &Path, locks: &mut Vec<(PathBuf, bool)>) -> bool {
    let rd = match std::fs::read_dir(dir) {
        Ok(rd) => rd,
        Err(e) => {
            say(&format!("cannot read {}: {e}", dir.display()));
            return false;
        }
    };
    for e in rd.flatten() {
        if e.file_name().as_encoded_bytes().ends_with(b".lock") {
            let is_dir = e.file_type().is_ok_and(|t| t.is_dir());
            locks.push((e.path(), is_dir));
        }
    }
    true
}

/// Whether `s` is a SHA-256 in lowercase hex.
fn is_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The bytes of the regular file `path` (a link to one is followed), read
/// once; Err unless their SHA-256 is `want`.
fn read_pinned(path: &Path, want: &str) -> Result<Vec<u8>, String> {
    use sha2::Digest as _;
    use std::io::Read as _;
    const LIMIT: u64 = 16 << 20;
    let f = crate::util::open_regular_file(path).map_err(|e| {
        format!(
            "{}: not a regular file that can be read: {e}",
            path.display()
        )
    })?;
    let mut body = Vec::new();
    f.take(LIMIT + 1)
        .read_to_end(&mut body)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    if body.len() as u64 > LIMIT {
        return Err(format!("{} is larger than {LIMIT} bytes", path.display()));
    }
    let got = crate::util::hex_lower(&sha2::Sha256::digest(&body));
    if got != want {
        return Err(format!(
            "{} has SHA-256 {got}, not the pinned {want}; a rollout that rewrites it updates the pin in the site file in the same change",
            path.display()
        ));
    }
    Ok(body)
}

/// A new file, mode 0600, in the temporary directory, holding `body`.
fn private_copy(body: &[u8]) -> Result<PathBuf, String> {
    let dir = std::env::temp_dir();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    for n in 0..100u32 {
        let p = dir.join(format!(
            "eb-pipeline-cache-config.{}.{nanos}.{n}",
            std::process::id()
        ));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&p)
        {
            Ok(mut f) => {
                if let Err(e) = f.write_all(body) {
                    let _ = std::fs::remove_file(&p);
                    return Err(format!("cannot write {}: {e}", p.display()));
                }
                return Ok(p);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("cannot create a file in {}: {e}", dir.display())),
        }
    }
    Err(format!("cannot create a file in {}", dir.display()))
}

/// The operation id of a cache finalisation: `RUN-TARGET` with every byte
/// outside `[A-Za-z0-9_-]` replaced by `_`, at most 128 bytes.
pub fn cache_operation(run_id: &str, target: &str) -> String {
    format!("{run_id}-{target}")
        .bytes()
        .take(128)
        .map(|b| {
            if b.is_ascii_alphanumeric() || b == b'_' || b == b'-' {
                b as char
            } else {
                '_'
            }
        })
        .collect()
}

/// `exec cache-finalize -- CMD...`: run a site's cache finaliser as
/// `[caches] finalize` describes it. Module purge, the init module
/// (EB_PIPELINE_CACHE_INIT_MODULE), a check that it left each variable of
/// EB_PIPELINE_CACHE_KEEP_ENV as it was, then each module of
/// EB_PIPELINE_CACHE_MODULES, all through Lmod's JSON interface. The
/// configuration (EB_PIPELINE_CACHE_CONFIG) is read once and its SHA-256
/// compared with EB_PIPELINE_CACHE_CONFIG_SHA256; CMD gets a private copy of
/// those bytes as EB_PIPELINE_CACHE_BOUND_CONFIG, removed when CMD ends. The
/// bindings file, when set, is compared with its pin and passed as
/// EB_LMOD_CACHE_BINDINGS and EB_LMOD_CACHE_BINDINGS_SHA256. The operation
/// id is EB_PIPELINE_CACHE_OPERATION. With EB_PIPELINE_CACHE_MODULE_ENV set
/// (the site's `[[modules.env]]`), the copy also carries that table as
/// `projection.module_env`. `${NAME}` in a word of CMD expands
/// from the environment after the loads. Exit 78 on any refusal, else CMD's
/// status.
pub fn cache_finalize(cmd: &[String]) -> i32 {
    match cache_finalize_steps(cmd) {
        Ok(code) => code,
        Err((code, msg)) => {
            say(&msg);
            code
        }
    }
}

fn cache_finalize_steps(cmd: &[String]) -> Result<i32, (i32, String)> {
    let refuse = |m: String| (crate::exit::REFUSED, m);
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let words = |k: &str| -> Vec<String> {
        var(k)
            .unwrap_or_default()
            .split_ascii_whitespace()
            .map(String::from)
            .collect()
    };
    if cmd.is_empty() {
        return Err((
            crate::exit::USAGE,
            "cache-finalize: no command to run".into(),
        ));
    }
    let config = var("EB_PIPELINE_CACHE_CONFIG")
        .ok_or_else(|| refuse("EB_PIPELINE_CACHE_CONFIG is not set".into()))?;
    let want = var("EB_PIPELINE_CACHE_CONFIG_SHA256")
        .filter(|s| is_sha256(s))
        .ok_or_else(|| {
            refuse(format!(
                "{config} has no pinned SHA-256: set config_sha256 in the target's [[caches.targets]] entry"
            ))
        })?;
    let init = var("EB_PIPELINE_CACHE_INIT_MODULE").ok_or_else(|| {
        refuse("no init module: set init_module in [caches] or in the target's entry".into())
    })?;
    let bindings = match var("EB_PIPELINE_CACHE_BINDINGS") {
        None => None,
        Some(b) => {
            let s = var("EB_PIPELINE_CACHE_BINDINGS_SHA256")
                .filter(|s| is_sha256(s))
                .ok_or_else(|| {
                    refuse(format!(
                        "{b} has no pinned SHA-256: set caches.bindings_sha256"
                    ))
                })?;
            Some((b, s))
        }
    };
    let lmod_cmd = std::env::var_os("EB_PIPELINE_LMOD_CMD")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("LMOD_CMD").filter(|v| !v.is_empty()))
        .ok_or_else(|| {
            refuse("no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job".into())
        })?;
    let load = |args: &[&str]| -> Result<(), (i32, String)> {
        let a: Vec<&OsStr> = args.iter().map(OsStr::new).collect();
        lmod(&lmod_cmd, &a).map_err(refuse)
    };
    let kept: Vec<(String, Option<String>)> = words("EB_PIPELINE_CACHE_KEEP_ENV")
        .into_iter()
        .map(|k| {
            let v = var(&k);
            (k, v)
        })
        .collect();
    load(&["purge"])?;
    load(&["load", &init])?;
    for (k, before) in &kept {
        if before.is_some() && var(k) != *before {
            return Err(refuse(format!(
                "module load {init} changed {k}, which the target's keep_env keeps"
            )));
        }
    }
    for m in words("EB_PIPELINE_CACHE_MODULES") {
        load(&["load", &m])?;
    }
    if let Some((b, s)) = &bindings {
        read_pinned(Path::new(b), s).map_err(refuse)?;
        std::env::set_var("EB_LMOD_CACHE_BINDINGS", b);
        std::env::set_var("EB_LMOD_CACHE_BINDINGS_SHA256", s);
    }
    let body = read_pinned(Path::new(&config), &want).map_err(refuse)?;
    let body = match var("EB_PIPELINE_CACHE_MODULE_ENV") {
        None => body,
        Some(table) => bind_module_env(&body, &table).map_err(refuse)?,
    };
    let operation = cache_operation(
        &var("EB_PIPELINE_RUN_ID").unwrap_or_else(|| "run".into()),
        &var("EB_PIPELINE_TARGET").unwrap_or_else(|| "target".into()),
    );
    std::env::set_var("EB_PIPELINE_CACHE_OPERATION", &operation);
    let copy = private_copy(&body).map_err(|m| (FAILED, m))?;
    std::env::set_var("EB_PIPELINE_CACHE_BOUND_CONFIG", &copy);
    let argv: Result<Vec<String>, String> = cmd
        .iter()
        .map(|w| {
            expand_vars(w, &|k| var(k)).ok_or_else(|| {
                format!("`{w}` names a variable that is not set, or a `${{` that is not closed")
            })
        })
        .collect();
    let result = match argv {
        Err(m) => Err(refuse(m)),
        Ok(argv) => Command::new(&argv[0])
            .args(&argv[1..])
            .status()
            .map_err(|e| (FAILED, format!("cannot run {}: {e}", argv[0])))
            .map(|st| {
                use std::os::unix::process::ExitStatusExt as _;
                st.code().unwrap_or_else(|| 128 + st.signal().unwrap_or(0))
            }),
    };
    let _ = std::fs::remove_file(&copy);
    result
}

/// Add the site's `[[modules.env]]` table (EB_PIPELINE_CACHE_MODULE_ENV) to
/// the bound copy of a cache configuration as `projection.module_env`, for
/// the projection to write into the modules each entry matches. The pinned
/// bytes were checked before this; only the private copy carries the table,
/// so the site file stays the one place it is written.
fn bind_module_env(body: &[u8], table: &str) -> Result<Vec<u8>, String> {
    let entries: serde_json::Value = serde_json::from_str(table)
        .map_err(|e| format!("EB_PIPELINE_CACHE_MODULE_ENV is not JSON: {e}"))?;
    if !entries.is_array() {
        return Err("EB_PIPELINE_CACHE_MODULE_ENV is not a list of [[modules.env]] entries".into());
    }
    let mut config: serde_json::Value = serde_json::from_slice(body)
        .map_err(|e| format!("the cache configuration is not JSON: {e}"))?;
    let projection = config
        .get_mut("projection")
        .and_then(|p| p.as_object_mut())
        .ok_or_else(|| {
            "[[modules.env]] needs a cache configuration with a projection: only a projected module can carry site settings".to_string()
        })?;
    if projection.contains_key("module_env") {
        return Err("the cache configuration already has projection.module_env: write the settings in the site file's [[modules.env]] instead".into());
    }
    projection.insert("module_env".into(), entries);
    let mut out = serde_json::to_vec_pretty(&config).map_err(|e| e.to_string())?;
    out.push(b'\n');
    Ok(out)
}

/// `exec env-dump FILE`: write this process's environment to FILE as
/// `NAME=VALUE` entries, each ended by a NUL byte, as `env -0` prints it.
/// FILE `-` is standard output, so a caller that reads the dump through a
/// pipe never puts it on disk.
pub fn env_dump(file: &Path) -> i32 {
    let mut out = Vec::new();
    for (k, v) in std::env::vars_os() {
        out.extend_from_slice(k.as_bytes());
        out.push(b'=');
        out.extend_from_slice(v.as_bytes());
        out.push(0);
    }
    if file == Path::new("-") {
        use std::io::Write;
        let mut stdout = std::io::stdout().lock();
        return match stdout.write_all(&out).and_then(|()| stdout.flush()) {
            Ok(()) => 0,
            Err(e) => {
                say(&format!(
                    "cannot write the environment to standard output: {e}"
                ));
                FAILED
            }
        };
    }
    match crate::util::write_atomic(file, &out) {
        Ok(()) => 0,
        Err(e) => {
            say(&format!("cannot write {}: {e}", file.display()));
            FAILED
        }
    }
}

/// `exec capture FILE -- CMD...`: run CMD with its standard output in FILE,
/// created or truncated.
pub fn capture(file: &Path, cmd: &[String]) -> i32 {
    let f = match OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o666)
        .custom_flags(libc::O_NOFOLLOW)
        .open(file)
    {
        Ok(f) => f,
        Err(e) => {
            say(&format!("cannot write {}: {e}", file.display()));
            return FAILED;
        }
    };
    // SAFETY: both descriptors are open; dup2 replaces standard output.
    if unsafe { libc::dup2(f.as_raw_fd(), libc::STDOUT_FILENO) } < 0 {
        say(&format!(
            "cannot redirect standard output to {}: {}",
            file.display(),
            std::io::Error::last_os_error()
        ));
        return FAILED;
    }
    drop(f);
    exec_argv(&os(cmd))
}

// ------------------------------------------------------------------ modules

/// What one `lmod json` call asks of the environment.
#[derive(Debug, Default, PartialEq)]
pub struct LmodChange {
    /// Variables to set, with their values.
    pub env: Vec<(String, String)>,
    /// Variables to remove.
    pub unset: Vec<String>,
}

/// Parse the output of `$LMOD_CMD json ...`: `{"env": {NAME: VALUE},
/// "unset": [NAME], "_mlstatus": true}`. Lmod's JSON encoder writes an empty
/// `unset` as `{}`. Err when Lmod reports a failure or the text is not that.
pub fn parse_lmod_json(text: &str) -> Result<LmodChange, String> {
    let v: serde_json::Value = serde_json::from_str(text.trim())
        .map_err(|e| format!("Lmod printed no JSON result ({e})"))?;
    if v["_mlstatus"] != serde_json::Value::Bool(true) {
        return Err("Lmod reported a failure".into());
    }
    let mut c = LmodChange::default();
    if let Some(env) = v["env"].as_object() {
        for (k, val) in env {
            let Some(s) = val.as_str() else {
                return Err(format!("Lmod set {k} to a value that is not text"));
            };
            c.env.push((k.clone(), s.to_string()));
        }
    }
    let names: Vec<&serde_json::Value> = match &v["unset"] {
        serde_json::Value::Array(a) => a.iter().collect(),
        serde_json::Value::Object(o) => o.values().collect(),
        _ => Vec::new(),
    };
    for n in names {
        match n.as_str() {
            Some(s) => c.unset.push(s.to_string()),
            None => return Err("Lmod named a variable to unset that is not text".into()),
        }
    }
    Ok(c)
}

/// Run `lmod json ARGS...` in this process's environment and apply what it
/// prints to that environment. Lmod's messages reach standard error.
fn lmod(cmd: &OsStr, args: &[&OsStr]) -> Result<(), String> {
    let what = args
        .iter()
        .map(|a| a.to_string_lossy())
        .collect::<Vec<_>>()
        .join(" ");
    let out = Command::new(cmd)
        .arg("json")
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output()
        .map_err(|e| format!("cannot run {}: {e}", Path::new(cmd).display()))?;
    let text = String::from_utf8_lossy(&out.stdout);
    let change = parse_lmod_json(&text).map_err(|e| format!("module {what}: {e}"))?;
    if !out.status.success() {
        return Err(format!("module {what}: Lmod exited {}", out.status));
    }
    for (k, v) in change.env {
        std::env::set_var(k, v);
    }
    for k in change.unset {
        std::env::remove_var(k);
    }
    Ok(())
}

/// `exec modules -- CMD...`: what the module wrapper did, through Lmod's JSON
/// interface: clear MODULEPATH when EB_PIPELINE_UNUSE_PATH is set, `module
/// purge`, `module use` EESSI_SITE_BOOTSTRAP_MODULEPATH when set, `module
/// load` each name of EB_PIPELINE_MODULES in order, then run CMD. The Lmod
/// command is EB_PIPELINE_LMOD_CMD (`modules.lmod_cmd`), else LMOD_CMD.
pub fn modules(cmd: &[String]) -> i32 {
    let var = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty());
    let Some(lmod_cmd) = var("EB_PIPELINE_LMOD_CMD").or_else(|| var("LMOD_CMD")) else {
        say("no Lmod command: set modules.lmod_cmd in the site file, or LMOD_CMD in the environment of the job");
        return FAILED;
    };
    if var("EB_PIPELINE_UNUSE_PATH").is_some() {
        std::env::set_var("MODULEPATH", "");
    }
    let mut steps: Vec<Vec<OsString>> = vec![vec!["purge".into()]];
    if let Some(b) = var("EESSI_SITE_BOOTSTRAP_MODULEPATH") {
        steps.push(vec!["use".into(), b]);
    }
    let names = std::env::var_os("EB_PIPELINE_MODULES").unwrap_or_default();
    for m in names
        .as_bytes()
        .split(|b| b.is_ascii_whitespace())
        .filter(|m| !m.is_empty())
    {
        steps.push(vec!["load".into(), OsString::from_vec(m.to_vec())]);
    }
    for s in &steps {
        let args: Vec<&OsStr> = s.iter().map(OsString::as_os_str).collect();
        if let Err(e) = lmod(&lmod_cmd, &args) {
            say(&e);
            return FAILED;
        }
    }
    exec_argv(&os(cmd))
}

// ------------------------------------------------------------------ shard-paths

/// `template` with each `${NAME}` replaced by `var(NAME)`; None when a name
/// is unset or empty, or a `${` is not closed.
pub fn expand_vars(template: &str, var: &dyn Fn(&str) -> Option<String>) -> Option<String> {
    let mut out = String::new();
    let mut rest = template;
    while let Some(i) = rest.find("${") {
        out.push_str(&rest[..i]);
        let after = &rest[i + 2..];
        let j = after.find('}')?;
        out.push_str(&var(&after[..j]).filter(|v| !v.is_empty())?);
        rest = &after[j + 1..];
    }
    out.push_str(rest);
    Some(out)
}

/// Whether `s` matches the shell pattern `pattern`, as fnmatch(3) reads it
/// with no flags: `*` matches a `/` too.
pub fn fnmatch(pattern: &str, s: &str) -> bool {
    let (Ok(p), Ok(s)) = (CString::new(pattern), CString::new(s)) else {
        return false;
    };
    // SAFETY: two NUL-terminated strings and no flags.
    unsafe { libc::fnmatch(p.as_ptr(), s.as_ptr(), 0) == 0 }
}

/// The installed module trees of an environment: the trees `templates`
/// name, then the MODULEPATH entries a pattern of `matches` takes, an entry
/// that ends in `/modules` standing for its `all` tree; each once, in that
/// order, and only the ones that are directories.
pub fn shard_module_dirs(
    templates: &[String],
    matches: &[String],
    var: &dyn Fn(&str) -> Option<String>,
) -> Vec<String> {
    let mut dirs: Vec<String> = templates
        .iter()
        .filter_map(|t| expand_vars(t, var))
        .collect();
    let modulepath = var("MODULEPATH").unwrap_or_default();
    for m in modulepath.split(':').filter(|m| !m.is_empty()) {
        if matches.iter().any(|g| fnmatch(g, m)) {
            dirs.push(match m.strip_suffix('/') {
                Some(m) => m.to_string(),
                None => m.to_string(),
            });
        }
    }
    let mut out: Vec<String> = Vec::new();
    for d in dirs {
        let d = if d.ends_with("/modules") {
            format!("{d}/all")
        } else {
            d
        };
        if !out.contains(&d) && Path::new(&d).is_dir() {
            out.push(d);
        }
    }
    out
}

/// EasyBuild's robot paths, in its order, from the `robot-paths (X) = ...`
/// line of `eb --show-config`.
pub fn show_config_robot_paths(text: &str) -> Vec<String> {
    for line in text.lines() {
        let Some(rest) = line.strip_prefix("robot-paths") else {
            continue;
        };
        let rest = rest.trim_start();
        let Some(rest) = rest.strip_prefix('(') else {
            continue;
        };
        let Some((tag, value)) = rest.split_once(')') else {
            continue;
        };
        if !tag.bytes().all(|b| b.is_ascii_uppercase()) {
            continue;
        }
        let Some(value) = value.trim_start().strip_prefix('=') else {
            continue;
        };
        return value
            .split(',')
            .map(str::trim)
            .filter(|p| !p.is_empty())
            .map(str::to_string)
            .collect();
    }
    Vec::new()
}

/// EasyBuild's robot paths in this environment, from `eb --show-config`.
pub fn eb_robot_paths() -> Result<Vec<String>, String> {
    let out = Command::new("eb")
        .arg("--show-config")
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output()
        .map_err(|e| format!("cannot run eb --show-config: {e}"))?;
    if !out.status.success() {
        return Err("eb --show-config failed".into());
    }
    let paths = show_config_robot_paths(&String::from_utf8_lossy(&out.stdout));
    if paths.is_empty() {
        return Err("eb --show-config gave no robot path".into());
    }
    Ok(paths)
}

/// `exec shard-paths`: append the installed module trees of this
/// environment to `cmd` as `--installed-modules-dir`, and with `robot` the
/// robot paths `eb --show-config` gives, last first as `--easyconfigs` (the
/// last tree wins in `stack shard`, the first in EasyBuild) and with
/// `build_robot` in EasyBuild's order as `--build-robot-path`; then run it.
pub fn shard_paths(
    matches: &[String],
    templates: &[String],
    robot: bool,
    build_robot: bool,
    cmd: &[String],
) -> i32 {
    let var = |k: &str| std::env::var(k).ok();
    let mut argv = cmd.to_vec();
    for d in shard_module_dirs(templates, matches, &var) {
        argv.push("--installed-modules-dir".into());
        argv.push(d);
    }
    if robot {
        let out = match Command::new("eb")
            .arg("--show-config")
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::inherit())
            .output()
        {
            Ok(o) => o,
            Err(e) => {
                say(&format!("cannot run eb --show-config: {e}"));
                return if e.kind() == std::io::ErrorKind::NotFound {
                    127
                } else {
                    126
                };
            }
        };
        if !out.status.success() {
            say("eb --show-config failed, so the shard plan has no robot paths");
            return out.status.code().unwrap_or(FAILED);
        }
        let paths = show_config_robot_paths(&String::from_utf8_lossy(&out.stdout));
        if paths.is_empty() {
            say("eb --show-config gave no robot path, which the shard plan needs");
            return crate::exit::REFUSED;
        }
        for p in paths.iter().rev() {
            argv.push("--easyconfigs".into());
            argv.push(p.clone());
        }
        if build_robot {
            for p in &paths {
                argv.push("--build-robot-path".into());
                argv.push(p.clone());
            }
        }
    }
    exec_argv(&os(&argv))
}

// ------------------------------------------------------------------ commit-pins

/// The commits the `--from-commit` options of `list` pin, lowercase, each
/// once, in order; an error names the first value that is not a full
/// 40-digit hexadecimal commit.
pub fn commit_pins(list: &str) -> Result<Vec<String>, String> {
    let lines = crate::util::parse_list(list).map_err(|e| e.msg)?;
    let mut pins: Vec<String> = Vec::new();
    for l in &lines {
        let mut words = l.args.iter();
        while let Some(w) = words.next() {
            let value = if w == "--from-commit" {
                words.next().map(String::as_str).unwrap_or("")
            } else if let Some(v) = w.strip_prefix("--from-commit=") {
                v
            } else {
                continue;
            };
            if value.len() != 40 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(format!(
                    "{}: --from-commit needs a full 40-digit commit, not `{value}`",
                    l.easyconfig
                ));
            }
            let v = value.to_ascii_lowercase();
            if !pins.contains(&v) {
                pins.push(v);
            }
        }
    }
    Ok(pins)
}

/// Run the git program `program` with `args`; whether it exited 0. Its
/// output goes to this step's standard error. It reads no system or global
/// git configuration of the host, and never asks for credentials.
fn git(program: &Path, args: &[&OsStr]) -> bool {
    Command::new(program)
        .args(args)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::from(
            std::io::stderr()
                .as_fd()
                .try_clone_to_owned()
                .expect("stderr"),
        ))
        .status()
        .is_ok_and(|s| s.success())
}

/// `exec commit-pins`: make the bare repository `repo` hold every commit
/// that a `--from-commit` line of `list` pins, under an exclusive lock on
/// `<repo>.lock`: clone it from `url` (blobless, `branch` only) when it is
/// missing, and fetch a commit it lacks from `url`, else from each of
/// `fallbacks`; then run `cmd`. 78 for a pin that is not a full commit,
/// 1 when git cannot give the repository a pinned commit.
pub fn commit_pins_step(
    git_program: &Path,
    repo: &Path,
    url: &str,
    fallbacks: &[String],
    branch: &str,
    list: &Path,
    cmd: &[String],
) -> i32 {
    if !git_program.is_absolute() {
        say(&format!(
            "--git {}: not an absolute path; no program is looked up on PATH",
            git_program.display()
        ));
        return crate::exit::REFUSED;
    }
    let text = match std::fs::read_to_string(list) {
        Ok(t) => t,
        Err(e) => {
            say(&format!("cannot read {}: {e}", list.display()));
            return FAILED;
        }
    };
    let pins = match commit_pins(&text) {
        Ok(p) => p,
        Err(e) => {
            say(&format!("{}: {e}", list.display()));
            return crate::exit::REFUSED;
        }
    };
    if !pins.is_empty() {
        if let Some(parent) = repo.parent() {
            if let Err(e) = std::fs::create_dir_all(parent) {
                say(&format!("cannot create {}: {e}", parent.display()));
                return FAILED;
            }
        }
        let mut lock_path = repo.as_os_str().to_owned();
        lock_path.push(".lock");
        // The lock is held until this step runs `cmd`: the file is opened
        // close-on-exec, so the exec closes it and releases the lock.
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&lock_path);
        let lock = match lock {
            Ok(f) => f,
            Err(e) => {
                say(&format!(
                    "cannot open {}: {e}",
                    Path::new(&lock_path).display()
                ));
                return FAILED;
            }
        };
        // SAFETY: `lock` is an open file for the whole call.
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
            say(&format!(
                "cannot lock {}: {}",
                Path::new(&lock_path).display(),
                std::io::Error::last_os_error()
            ));
            return FAILED;
        }
        let r = repo.as_os_str();
        if !repo.exists()
            && !git(
                git_program,
                &[
                    "clone".as_ref(),
                    "--bare".as_ref(),
                    "--filter=blob:none".as_ref(),
                    "--depth=1".as_ref(),
                    "--single-branch".as_ref(),
                    "--branch".as_ref(),
                    branch.as_ref(),
                    url.as_ref(),
                    r,
                ],
            )
        {
            say(&format!("git cannot clone {url} into {}", repo.display()));
            return FAILED;
        }
        let mut fetched = 0;
        for pin in &pins {
            let object = format!("{pin}^{{commit}}");
            if git(
                git_program,
                &[
                    "-C".as_ref(),
                    r,
                    "cat-file".as_ref(),
                    "-e".as_ref(),
                    object.as_ref(),
                ],
            ) {
                continue;
            }
            let got = std::iter::once(url)
                .chain(fallbacks.iter().map(String::as_str))
                .any(|u| {
                    git(
                        git_program,
                        &[
                            "-C".as_ref(),
                            r,
                            "fetch".as_ref(),
                            "--filter=blob:none".as_ref(),
                            "--depth=1".as_ref(),
                            "--no-tags".as_ref(),
                            u.as_ref(),
                            pin.as_ref(),
                        ],
                    )
                });
            if !got {
                say(&format!(
                    "no remote gives commit {pin} to {}",
                    repo.display()
                ));
                return FAILED;
            }
            fetched += 1;
        }
        say(&format!(
            "{} holds the {} pinned commits; {fetched} fetched",
            repo.display(),
            pins.len()
        ));
    }
    exec_argv(&os(cmd))
}

#[cfg(test)]
mod tests {
    #[test]
    fn easybuild_roots_follow_easybuild_precedence() {
        use std::path::PathBuf;
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |k: &str| {
                pairs
                    .iter()
                    .find(|(n, _)| *n == k)
                    .map(|(_, v)| v.to_string())
            }
        };
        let base = env(&[("EASYBUILD_INSTALLPATH", "/eessi/zen4")]);
        assert_eq!(
            super::easybuild_roots(&base).unwrap(),
            (
                PathBuf::from("/eessi/zen4/software"),
                PathBuf::from("/eessi/zen4/modules")
            )
        );
        let split = env(&[
            ("EASYBUILD_INSTALLPATH", "/eessi/zen4"),
            ("EASYBUILD_INSTALLPATH_SOFTWARE", "/split/sw"),
            ("EASYBUILD_INSTALLPATH_MODULES", ""),
        ]);
        assert_eq!(
            super::easybuild_roots(&split).unwrap(),
            (
                PathBuf::from("/split/sw"),
                PathBuf::from("/eessi/zen4/modules")
            )
        );
        let none = env(&[("EASYBUILD_INSTALLPATH_SOFTWARE", "/split/sw")]);
        let e = super::easybuild_roots(&none).unwrap_err();
        assert!(
            e.contains("neither EASYBUILD_INSTALLPATH_MODULES nor EASYBUILD_INSTALLPATH"),
            "{e}"
        );
        let relative = env(&[("EASYBUILD_INSTALLPATH", "eessi")]);
        let e = super::easybuild_roots(&relative).unwrap_err();
        assert!(e.contains("eessi/software is not an absolute path"), "{e}");
    }

    #[test]
    fn commit_pins_are_full_commits_each_once() {
        let a = "a".repeat(40);
        let b = "B".repeat(40);
        let list = format!(
            "# --from-commit=zz\nFoo-1.eb --from-commit={a}\nBar-1.eb --from-commit {b} --rebuild\nBaz-1.eb --from-commit={a}\nQux-1.eb\n"
        );
        assert_eq!(
            super::commit_pins(&list).unwrap(),
            [a.clone(), "b".repeat(40)]
        );
        let e = super::commit_pins("Foo-1.eb --from-commit=abc123\n").unwrap_err();
        assert!(
            e.contains("needs a full 40-digit commit, not `abc123`"),
            "{e}"
        );
        let e = super::commit_pins("Foo-1.eb --from-commit\n").unwrap_err();
        assert!(e.contains("not ``"), "{e}");
    }

    #[test]
    fn a_template_names_its_variables_or_nothing() {
        let var = |k: &str| match k {
            "A" => Some("/a".to_string()),
            "E" => Some(String::new()),
            _ => None,
        };
        assert_eq!(
            super::expand_vars("${A}/modules/all", &var).as_deref(),
            Some("/a/modules/all")
        );
        assert_eq!(super::expand_vars("${E}/x", &var), None);
        assert_eq!(super::expand_vars("${U}/x", &var), None);
        assert_eq!(super::expand_vars("${A", &var), None);
        assert_eq!(
            super::expand_vars("/plain", &var).as_deref(),
            Some("/plain")
        );
    }

    #[test]
    fn the_robot_paths_line_of_show_config_reads_in_order() {
        let text = "#\n# Current EasyBuild configuration\n#\nbuildpath      (E) = /tmp\nrobot-paths    (E) = /a/easyconfigs, /b ,/c\nrobot-paths-x (D) = /no\n";
        assert_eq!(
            super::show_config_robot_paths(text),
            ["/a/easyconfigs", "/b", "/c"]
        );
        assert!(super::show_config_robot_paths("robot-paths (e) = /a\n").is_empty());
        assert!(super::show_config_robot_paths("").is_empty());
    }

    #[test]
    fn module_trees_come_from_templates_and_matching_modulepath_entries() {
        let root = tempfile::tempdir().unwrap();
        let r = root.path().display().to_string();
        for d in [
            "sw/modules/all",
            "x/2026.06/zen4/modules/all",
            "y/2026.06/a100/modules/all",
            "z/2025/modules/all",
        ] {
            std::fs::create_dir_all(root.path().join(d)).unwrap();
        }
        let mp = format!("{r}/x/2026.06/zen4/modules/all:{r}/y/2026.06/a100/modules:{r}/z/2025/modules/all:{r}/gone/2026.06/q/modules");
        let var = |k: &str| match k {
            "MODULEPATH" => Some(mp.clone()),
            "SW" => Some(format!("{r}/sw")),
            _ => None,
        };
        let dirs = super::shard_module_dirs(
            &[
                "${SW}/modules/all".into(),
                "${UNSET}/modules/all".into(),
                "${SW}/modules".into(),
            ],
            &[
                "*/2026.06/*/modules/all".into(),
                "*/2026.06/*/modules".into(),
            ],
            &var,
        );
        assert_eq!(
            dirs,
            [
                format!("{r}/sw/modules/all"),
                format!("{r}/x/2026.06/zen4/modules/all"),
                format!("{r}/y/2026.06/a100/modules/all"),
            ]
        );
    }

    #[test]
    fn a_job_dir_with_an_unknown_user_is_refused_not_left_empty() {
        assert_eq!(
            super::fill_job_dir("/s/{user}/{job}", "7", Some("ann")).as_deref(),
            Some("/s/ann/7")
        );
        assert_eq!(super::fill_job_dir("/s/{user}/{job}", "7", None), None);
        assert_eq!(
            super::fill_job_dir("/s/{job}", "7", None).as_deref(),
            Some("/s/7")
        );
    }

    use super::*;

    #[test]
    fn lmod_json_with_an_empty_unset_object() {
        let c =
            parse_lmod_json(r#"{"alias":{},"_mlstatus":true,"unset":{},"env":{"A":"1"}}"#).unwrap();
        assert_eq!(c.env, vec![("A".to_string(), "1".to_string())]);
        assert!(c.unset.is_empty());
    }

    #[test]
    fn lmod_json_with_an_unset_array() {
        let c = parse_lmod_json(r#"{"_mlstatus":true,"unset":["B","C"],"env":{}}"#).unwrap();
        assert_eq!(c.unset, vec!["B".to_string(), "C".to_string()]);
    }

    #[test]
    fn lmod_json_failure_and_garbage_are_errors() {
        assert!(parse_lmod_json(r#"{"_mlstatus":false}"#).is_err());
        assert!(parse_lmod_json("Lmod has detected the following error").is_err());
    }

    #[test]
    fn physical_keeps_missing_components() {
        let d = tempfile::tempdir().unwrap();
        let real = d.path().join("real");
        std::fs::create_dir(&real).unwrap();
        let link = d.path().join("link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let got = physical(&link.join("a/b")).unwrap();
        assert_eq!(got, std::fs::canonicalize(&real).unwrap().join("a/b"));
    }
}

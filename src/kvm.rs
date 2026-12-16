//! `eb-pipeline exec kvm`: run one job script inside a disposable KVM guest
//! as the calling, unprivileged user.
//!
//! The guest's root and each share are exported by virtiofsd at the same
//! absolute path; the guest has no network, only loopback. QEMU runs with
//! `,enforce` on the CPU model, so a model the host cannot provide fails
//! rather than running with fewer features. Exit status: the job's, read from
//! the guest's status port; 120 a guest init error; 124 a timeout; 125 no
//! status from the guest; 2 a refused request.

use std::ffi::CString;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// What `exec kvm` was asked to run.
#[derive(Debug, Clone, Default)]
pub struct KvmJob {
    /// Pinned QEMU helper directory: `libexec/qemu-kvm`,
    /// `libexec/virtiofsd` (run with the bundle's `lib`), `guest/vmlinuz`,
    /// `guest/initramfs.img`.
    pub runtime_root: Option<PathBuf>,
    /// SHA-256 of the admitted context receipt, lowercase hex.
    pub receipt_digest: String,
    /// Guest root filesystem, exported read-only.
    pub root: PathBuf,
    /// Extra read-only shares.
    pub ro: Vec<PathBuf>,
    /// Writable shares.
    pub rw: Vec<PathBuf>,
    /// vCPUs.
    pub cpus: u32,
    /// Guest RAM in MiB.
    pub mem: u64,
    /// QEMU `-cpu` string; must contain `,enforce`.
    pub cpu: Option<String>,
    /// HOME inside the guest; the first writable share when unset.
    pub home: Option<PathBuf>,
    /// Working directory inside the guest; HOME when unset.
    pub cwd: Option<PathBuf>,
    /// Host directory for console.log, status and the virtiofsd logs.
    pub logdir: Option<PathBuf>,
    /// Seconds before the guest is stopped.
    pub timeout: Option<u64>,
    /// An interactive guest shell on this terminal instead of the job.
    pub shell: bool,
    /// The site architecture root the guest builds into, `kb.arch`; a
    /// physical directory.
    pub site_arch: Option<PathBuf>,
    /// The identity files (passwd, group, hosts) the guest uses, `kb.identity`.
    pub identity: Option<PathBuf>,
    /// The KVM device; QEMU never falls back to TCG.
    pub kvm_device: PathBuf,
    /// A static eb-pipeline that becomes the guest's PID 1 from an
    /// initramfs built at launch; the job is then a guest job spec.
    pub guest_init: Option<PathBuf>,
    /// Links of the guest's view directory, `LINK=TARGET` (with `guest_init`).
    pub guest_links: Vec<String>,
    /// The job script.
    pub job: Option<PathBuf>,
}

/// The Ice Lake candidate the KVM route was proven with.
pub const DEFAULT_CPU: &str = "Icelake-Server-v7,vendor=GenuineIntel,hle=off,rtm=off,ibrs-all=off,la57=off,pcid=off,taa-no=off,enforce";

/// The longest kernel command line the guest kernel takes, in bytes.
pub const APPEND_LIMIT: usize = 2000;

const REFUSED: i32 = 2;
const TIMED_OUT: i32 = 124;
const NO_STATUS: i32 = 125;

fn say(msg: &str) {
    let _ = writeln!(std::io::stderr(), "kvm-job: {msg}");
}

/// Whether the `-cpu` string enforces its model and is not a passthrough.
pub fn cpu_problem(cpu: &str) -> Option<&'static str> {
    if !format!(",{cpu},").contains(",enforce,") {
        return Some("--cpu must contain ,enforce");
    }
    if cpu.starts_with("host") || cpu.starts_with("max") {
        return Some("host/max CPU passthrough is not allowed");
    }
    None
}

/// `kb.admission=DIGEST`, for a SHA-256 in lowercase hex only.
pub fn admission_argument(digest: &str) -> Option<String> {
    let ok = digest.len() == 64
        && digest
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
    ok.then(|| format!("kb.admission={digest}"))
}

/// The physical directory `p` names, refused when it is not a directory or
/// holds a blank, a colon or a comma, which the kernel command line and the
/// share list would split on.
pub fn canon(p: &Path) -> Result<PathBuf, String> {
    let c = std::fs::canonicalize(p).map_err(|_| format!("not a directory: {}", p.display()))?;
    if !c.is_dir() {
        return Err(format!("not a directory: {}", p.display()));
    }
    let s = c.to_string_lossy();
    if s.chars()
        .any(|ch| ch.is_whitespace() || ch == ':' || ch == ',')
    {
        return Err(format!("unsupported character in path: {s}"));
    }
    Ok(c)
}

/// Deduplicate canonical share paths and drop any directory that lies inside
/// another share, keeping the order, so no mount can shadow another.
pub fn collapse_shares(dirs: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut unique: Vec<PathBuf> = Vec::with_capacity(dirs.len());
    for d in dirs {
        if !unique.contains(&d) {
            unique.push(d);
        }
    }
    unique
        .iter()
        .filter(|d| !unique.iter().any(|r| r != *d && d.starts_with(r)))
        .cloned()
        .collect()
}

/// Deduplicate canonical writable shares while keeping the first share first
/// and unchanged.
///
/// Any later share that is a strict ancestor of the first share is refused so
/// a broader `--rw` cannot drop the first share or widen guest writes; nested
/// shares inside an earlier share are dropped as in [`collapse_shares`].
pub fn collapse_rw_shares(dirs: Vec<PathBuf>) -> Result<Vec<PathBuf>, String> {
    if let Some(first) = dirs.first() {
        for d in &dirs[1..] {
            if d != first && first.starts_with(d) {
                return Err(format!(
                    "writable share {} may not be an ancestor of the first writable share {}",
                    d.display(),
                    first.display()
                ));
            }
        }
    }
    Ok(collapse_shares(dirs))
}

/// Whether `p` is visible in the guest: inside a share, or anywhere when the
/// root is the host's.
pub fn visible(p: &Path, root: &Path, shares: &[PathBuf]) -> bool {
    shares.iter().any(|d| p.starts_with(d)) || root == Path::new("/")
}

/// The last `KB_EXIT=N` the guest wrote to its status port.
pub fn guest_exit(status: &str) -> Option<i32> {
    status.lines().rev().find_map(|l| {
        let d: String = l
            .strip_prefix("KB_EXIT=")?
            .chars()
            .take_while(char::is_ascii_digit)
            .collect();
        d.parse().ok()
    })
}

fn access(p: &Path, mode: libc::c_int) -> bool {
    let Ok(c) = CString::new(p.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    // SAFETY: a NUL-terminated path and a mode.
    unsafe { libc::access(c.as_ptr(), mode) == 0 }
}

fn user_name(uid: u32) -> String {
    let mut pw: libc::passwd = unsafe { std::mem::zeroed() };
    let mut buf = vec![0 as libc::c_char; 4096];
    let mut out: *mut libc::passwd = std::ptr::null_mut();
    // SAFETY: valid buffers; `out` is set only on success.
    let rc = unsafe { libc::getpwuid_r(uid, &mut pw, buf.as_mut_ptr(), buf.len(), &mut out) };
    if rc == 0 && !out.is_null() {
        // SAFETY: getpwuid_r filled pw_name with a NUL-terminated string in buf.
        let n = unsafe { std::ffi::CStr::from_ptr(pw.pw_name) };
        if let Ok(s) = n.to_str() {
            if !s.is_empty() {
                return s.to_string();
            }
        }
    }
    std::env::var("USER")
        .ok()
        .filter(|u| !u.is_empty())
        .unwrap_or_else(|| format!("uid{uid}"))
}

fn groups() -> Vec<u32> {
    // SAFETY: a first call with size 0 returns the count.
    let n = unsafe { libc::getgroups(0, std::ptr::null_mut()) };
    let mut g = vec![0 as libc::gid_t; n.max(0) as usize];
    // SAFETY: `g` holds `n` entries.
    let n = unsafe { libc::getgroups(n, g.as_mut_ptr()) };
    g.truncate(n.max(0) as usize);
    // SAFETY: no arguments.
    let primary = unsafe { libc::getegid() };
    // `id -G` lists the effective group first, then the others once each.
    let mut out = vec![primary];
    out.extend(g.into_iter().filter(|x| *x != primary));
    out
}

fn uname() -> (String, String) {
    let mut u: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: `u` is a valid buffer for uname(2).
    if unsafe { libc::uname(&mut u) } != 0 {
        return (String::new(), String::new());
    }
    let f = |a: &[libc::c_char]| {
        // SAFETY: uname(2) NUL-terminates each field.
        unsafe { std::ffi::CStr::from_ptr(a.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    };
    (f(&u.nodename), f(&u.release))
}

fn now() -> String {
    chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

/// A new directory, mode 0700, under `parent`.
fn private_dir(parent: &Path) -> Result<PathBuf, String> {
    let tmpl = parent.join("kvm-job.XXXXXX");
    let mut b = CString::new(tmpl.as_os_str().as_encoded_bytes())
        .map_err(|_| "runtime directory path holds a NUL".to_string())?
        .into_bytes_with_nul();
    // SAFETY: a writable NUL-terminated template ending in XXXXXX.
    let p = unsafe { libc::mkdtemp(b.as_mut_ptr().cast()) };
    if p.is_null() {
        return Err(format!(
            "cannot create a directory in {}: {}",
            parent.display(),
            std::io::Error::last_os_error()
        ));
    }
    b.pop();
    let d = PathBuf::from(<std::ffi::OsString as std::os::unix::ffi::OsStringExt>::from_vec(b));
    std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("cannot restrict {}: {e}", d.display()))?;
    Ok(d)
}

fn log_file(p: &Path) -> Result<File, String> {
    OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o644)
        .open(p)
        .map_err(|e| format!("cannot write {}: {e}", p.display()))
}

/// The children of one guest: stopped and reaped when dropped.
struct Children(Vec<Child>);

impl Drop for Children {
    fn drop(&mut self) {
        for c in &mut self.0 {
            let _ = c.kill();
        }
        for c in &mut self.0 {
            let _ = c.wait();
        }
    }
}

fn die_with_parent(c: &mut Command) {
    // SAFETY: prctl is async-signal-safe; no allocation in the closure.
    unsafe {
        c.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
            Ok(())
        });
    }
}

/// Start virtiofsd for one share and wait for its socket.
/// A program of the runtime bundle, `libexec/NAME`, run as the bundle's own
/// wrapper ran it: by its physical path, with the libraries of the bundle it
/// resolves into (`../lib`) first.
fn bundled(here: &Path, name: &str) -> Result<Command, String> {
    let link = here.join("libexec").join(name);
    let exe = std::fs::canonicalize(&link)
        .map_err(|e| format!("runtime program {}: {e}", link.display()))?;
    let base = exe
        .parent()
        .and_then(Path::parent)
        .ok_or_else(|| format!("runtime program {} has no bundle root", exe.display()))?
        .to_path_buf();
    let mut c = Command::new(&exe);
    c.env("LD_LIBRARY_PATH", base.join("lib"));
    if name == "qemu-kvm" {
        c.env("QEMU_MODULE_DIR", base.join("lib/qemu-modules"));
    }
    Ok(c)
}

fn start_share(
    here: &Path,
    rundir: &Path,
    logdir: &Path,
    tag: &str,
    dir: &Path,
    readonly: bool,
    children: &mut Children,
) -> Result<(), String> {
    let log = log_file(&logdir.join(format!("virtiofsd-{tag}.log")))?;
    let err = log.try_clone().map_err(|e| e.to_string())?;
    let mut c = bundled(here, "virtiofsd")?;
    c.current_dir(rundir)
        .arg(format!("--socket-path={tag}.sock"))
        .arg(format!("--shared-dir={}", dir.display()))
        .args([
            "--sandbox=none",
            "--inode-file-handles=never",
            "--rlimit-nofile=0",
            "--log-level=warn",
            // The guest reads and keeps the POSIX ACLs of the trees it
            // publishes into; without this every ACL read is EOPNOTSUPP.
            "--posix-acl",
        ]);
    if readonly {
        c.arg("--readonly");
    }
    c.arg("--cache=never")
        .stdin(Stdio::null())
        .stdout(log)
        .stderr(err);
    die_with_parent(&mut c);
    let child = c
        .spawn()
        .map_err(|e| format!("cannot start virtiofsd for {}: {e}", dir.display()))?;
    children.0.push(child);
    let sock = rundir.join(format!("{tag}.sock"));
    for _ in 0..100 {
        if std::fs::symlink_metadata(&sock).is_ok_and(|m| m.file_type().is_socket()) {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err(format!(
        "virtiofsd for {} did not start (see {}/virtiofsd-{tag}.log)",
        dir.display(),
        logdir.display()
    ))
}

/// Run QEMU, stopping it with SIGTERM after `timeout` and SIGKILL 30 s later.
/// Returns QEMU's status, 124 when it was stopped for the timeout.
fn run_qemu(mut c: Command, timeout: Option<u64>) -> Result<i32, String> {
    die_with_parent(&mut c);
    let mut child = c.spawn().map_err(|e| format!("cannot start QEMU: {e}"))?;
    let code = |s: std::process::ExitStatus| {
        use std::os::unix::process::ExitStatusExt as _;
        s.code().unwrap_or_else(|| 128 + s.signal().unwrap_or(0))
    };
    let Some(secs) = timeout else {
        return child.wait().map(code).map_err(|e| e.to_string());
    };
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(s) = child.try_wait().map_err(|e| e.to_string())? {
            return Ok(code(s));
        }
        if Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    // SAFETY: signalling our own child by its pid.
    unsafe { libc::kill(child.id() as libc::pid_t, libc::SIGTERM) };
    let grace = Instant::now() + Duration::from_secs(30);
    while Instant::now() < grace {
        if child.try_wait().map_err(|e| e.to_string())?.is_some() {
            return Ok(TIMED_OUT);
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    let _ = child.kill();
    let _ = child.wait();
    Ok(TIMED_OUT)
}

/// The `kb.view` and `kb.link` words for the guest's links, `LINK=TARGET`
/// each, all in one directory of the guest.
fn own_init_words(links: &[String]) -> Result<String, String> {
    let mut words = String::new();
    let mut view: Option<PathBuf> = None;
    for l in links {
        let (link, target) = l
            .split_once('=')
            .ok_or_else(|| format!("--guest-link {l:?} is not LINK=TARGET"))?;
        let (link, target) = (Path::new(link), Path::new(target));
        let clean = |p: &Path| {
            p.is_absolute()
                && !p
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
                && !p.to_string_lossy().contains([' ', ':', ','])
        };
        if !clean(link) || !clean(target) {
            return Err(format!(
                "--guest-link {l:?}: both sides must be absolute, without .., spaces, : or ,"
            ));
        }
        let parent = link.parent().unwrap_or(Path::new("/")).to_path_buf();
        if parent == Path::new("/") {
            return Err(format!("--guest-link {l:?}: the link may not sit in /"));
        }
        match &view {
            None => {
                words.push_str(&format!(" kb.view={}", parent.display()));
                view = Some(parent);
            }
            Some(v) if *v == parent => {}
            Some(v) => {
                return Err(format!(
                    "--guest-link {l:?} is outside {}, the view of the others",
                    v.display()
                ))
            }
        }
        words.push_str(&format!(" kb.link={}:{}", link.display(), target.display()));
    }
    Ok(words)
}

/// Write the initramfs whose PID 1 is INIT, a static eb-pipeline, with the
/// runtime's guest kernel modules, into RUNDIR.
fn own_initramfs(init: &Path, here: &Path, rundir: &Path) -> Result<PathBuf, String> {
    let bytes = std::fs::read(init).map_err(|e| format!("--guest-init {}: {e}", init.display()))?;
    if !crate::guest::static_elf(&bytes) {
        return Err(format!(
            "--guest-init {} is not a static 64-bit ELF; the guest has no loader",
            init.display()
        ));
    }
    let modules = crate::guest::runtime_modules(&here.join("guest/modules"))?;
    let path = rundir.join("initramfs.cpio");
    crate::util::write_atomic(&path, &crate::guest::initramfs(&bytes, &modules))
        .map_err(|e| format!("cannot write {}: {e}", path.display()))?;
    Ok(path)
}

/// `exec kvm`: see the module documentation.
pub fn run(job: &KvmJob) -> i32 {
    match run_steps(job) {
        Ok(rc) => rc,
        Err(m) => {
            say(&m);
            REFUSED
        }
    }
}

fn run_steps(j: &KvmJob) -> Result<i32, String> {
    let runtime_root = j
        .runtime_root
        .clone()
        .or_else(|| {
            std::env::var_os("KB_RUNTIME_ROOT")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
        })
        .ok_or("--runtime-root is required")?;
    let admission =
        admission_argument(&j.receipt_digest).ok_or("invalid admission receipt digest")?;
    // SAFETY: no arguments.
    let uid = unsafe { libc::getuid() };
    if uid == 0 {
        return Err("run as the unprivileged build user, not root".into());
    }
    if !j.shell && j.job.is_none() {
        return Err("no job script given".into());
    }
    let cpu = j
        .cpu
        .clone()
        .or_else(|| std::env::var("KB_CPU").ok().filter(|v| !v.is_empty()))
        .unwrap_or_else(|| DEFAULT_CPU.to_string());
    if let Some(p) = cpu_problem(&cpu) {
        return Err(p.into());
    }
    let kvm = &j.kvm_device;
    if !access(kvm, libc::R_OK | libc::W_OK) {
        return Err(format!(
            "{} not accessible; refusing to fall back to TCG",
            kvm.display()
        ));
    }
    let here = canon(&runtime_root)?;
    let root = canon(&j.root)?;
    let ro = collapse_shares(
        j.ro.iter()
            .map(|p| canon(p))
            .collect::<Result<Vec<_>, _>>()?,
    );
    let mut rw = Vec::new();
    for p in &j.rw {
        let c = canon(p)?;
        if !access(&c, libc::W_OK) {
            return Err(format!("not writable by uid {uid}: {}", c.display()));
        }
        rw.push(c);
    }
    let rw = collapse_rw_shares(rw)?;
    let home = j
        .home
        .clone()
        .or_else(|| rw.first().cloned())
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    let cwd = j.cwd.clone().unwrap_or_else(|| home.clone());
    let job = match &j.job {
        None => None,
        Some(p) => {
            let c = std::fs::canonicalize(p)
                .ok()
                .filter(|c| c.is_file())
                .ok_or("job script not found")?;
            let shares: Vec<PathBuf> = rw.iter().chain(ro.iter()).cloned().collect();
            if !visible(&c, &root, &shares) {
                return Err(format!(
                    "job script {} is not inside a shared directory",
                    c.display()
                ));
            }
            Some(c)
        }
    };
    let logdir = match &j.logdir {
        Some(d) => d.clone(),
        None => std::env::current_dir()
            .map_err(|e| e.to_string())?
            .join(format!(
                "kvm-job-logs.{}",
                chrono::Local::now().format("%Y%m%dT%H%M%S")
            )),
    };
    std::fs::create_dir_all(&logdir)
        .map_err(|e| format!("cannot create {}: {e}", logdir.display()))?;
    let logdir = std::fs::canonicalize(&logdir).map_err(|e| e.to_string())?;
    let runtime_parent = std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .ok_or("XDG_RUNTIME_DIR: Slurm job-local runtime directory required")?;
    let rundir = private_dir(&runtime_parent)?;
    let result = guest(
        j,
        &here,
        &root,
        &ro,
        &rw,
        &home,
        &cwd,
        job.as_deref(),
        &logdir,
        &rundir,
        &cpu,
        &admission,
        uid,
    );
    let _ = std::fs::remove_dir_all(&rundir);
    result
}

#[allow(clippy::too_many_arguments)]
fn guest(
    j: &KvmJob,
    here: &Path,
    root: &Path,
    ro: &[PathBuf],
    rw: &[PathBuf],
    home: &Path,
    cwd: &Path,
    job: Option<&Path>,
    logdir: &Path,
    rundir: &Path,
    cpu: &str,
    admission: &str,
    uid: u32,
) -> Result<i32, String> {
    let mut append =
        format!("console=ttyS0 panic=-1 quiet loglevel=4 nopv rdinit=/init {admission}");
    if let Some(arch) = &j.site_arch {
        if canon(arch)? != *arch {
            return Err(format!(
                "the site architecture root {} is not a physical directory",
                arch.display()
            ));
        }
        append.push_str(&format!(" kb.arch={}", arch.display()));
    }
    if let Some(id) = &j.identity {
        append.push_str(&format!(" kb.identity={}", canon(id)?.display()));
    }
    let initrd = match &j.guest_init {
        None => {
            if !j.guest_links.is_empty() {
                return Err("--guest-link needs --guest-init".into());
            }
            here.join("guest/initramfs.img")
        }
        Some(init) => {
            if j.shell {
                return Err("--shell needs the runtime's own init, not --guest-init".into());
            }
            if let Some(job) = job {
                crate::guest::read_spec(job)?;
            }
            append.push_str(&own_init_words(&j.guest_links)?);
            own_initramfs(init, here, rundir)?
        }
    };
    let mut shares: Vec<(String, &Path, bool)> = Vec::with_capacity(1 + ro.len() + rw.len());
    shares.push(("r0".into(), root, true));
    let mut n = 1;
    for d in ro {
        let tag = format!("s{n}");
        append.push_str(&format!(" kb.share={tag}:ro:{}", d.display()));
        shares.push((tag, d.as_path(), true));
        n += 1;
    }
    for d in rw {
        let tag = format!("s{n}");
        append.push_str(&format!(" kb.share={tag}:rw:{}", d.display()));
        shares.push((tag, d.as_path(), false));
        n += 1;
    }
    // SAFETY: no arguments.
    let gid = unsafe { libc::getgid() };
    let groups = groups()
        .iter()
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(",");
    append.push_str(&format!(
        " kb.uid={uid} kb.gid={gid} kb.groups={groups} kb.user={} kb.home={} kb.cwd={}",
        user_name(uid),
        home.display(),
        cwd.display()
    ));
    if let Some(job) = job {
        append.push_str(&format!(" kb.job={}", job.display()));
    }
    if j.shell {
        append.push_str(" kb.shell=1");
    }
    if append.len() >= APPEND_LIMIT {
        for part in append.split(' ') {
            say(&format!(
                "cmdline {:5} {}",
                part.len(),
                part.split('=').next().unwrap_or(part)
            ));
        }
        return Err(format!(
            "kernel command line too long ({} bytes); use fewer/shorter shares",
            append.len()
        ));
    }
    let mut children = Children(Vec::new());
    let mut devs: Vec<String> = Vec::new();
    for (tag, dir, readonly) in &shares {
        start_share(here, rundir, logdir, tag, dir, *readonly, &mut children)?;
        devs.extend([
            "-chardev".into(),
            format!("socket,id={tag},path={tag}.sock"),
            "-device".into(),
            format!("vhost-user-fs-pci,chardev={tag},tag={tag}"),
        ]);
    }
    log_file(&logdir.join("status"))?;
    let console = if j.shell {
        vec!["-serial".to_string(), "mon:stdio".into()]
    } else {
        vec![
            "-serial".to_string(),
            format!("file:{}/console.log", logdir.display()),
        ]
    };
    let mut argv: Vec<String> = vec![
        here.join("libexec/qemu-kvm").display().to_string(),
        "-name".into(),
        "kvm-job".into(),
        "-nodefaults".into(),
        "-no-user-config".into(),
        "-display".into(),
        "none".into(),
        "-no-reboot".into(),
        "-machine".into(),
        "q35,accel=kvm,usb=off,dump-guest-core=off".into(),
        "-cpu".into(),
        cpu.into(),
        "-smp".into(),
        j.cpus.to_string(),
        "-m".into(),
        j.mem.to_string(),
        "-object".into(),
        format!("memory-backend-memfd,id=mem,size={}M,share=on", j.mem),
        "-numa".into(),
        "node,memdev=mem".into(),
        "-sandbox".into(),
        "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny".into(),
        "-nic".into(),
        "none".into(),
        "-device".into(),
        "virtio-rng-pci".into(),
        "-kernel".into(),
        here.join("guest/vmlinuz").display().to_string(),
        "-initrd".into(),
        initrd.display().to_string(),
        "-append".into(),
        append,
    ];
    argv.extend(console);
    argv.extend([
        "-serial".into(),
        format!("file:{}/status", logdir.display()),
    ]);
    argv.extend(devs);
    let line = argv
        .iter()
        .map(|a| crate::util::quote(a))
        .collect::<Vec<_>>()
        .join(" ");
    crate::util::write_atomic(
        &logdir.join("qemu-cmdline.txt"),
        format!("{line}\n").as_bytes(),
    )
    .map_err(|e| format!("cannot write qemu-cmdline.txt: {e}"))?;
    let (host, kernel) = uname();
    let mut info = format!(
        "start: {} host={host} kernel={kernel} uid={uid}\ncpu: {cpu}\nroot(ro): {}\n",
        now(),
        root.display()
    );
    for d in ro {
        info.push_str(&format!("ro: {}\n", d.display()));
    }
    for d in rw {
        info.push_str(&format!("rw: {}\n", d.display()));
    }
    info.push_str(&format!(
        "job: {}\n",
        job.map_or_else(|| "<shell>".to_string(), |p| p.display().to_string())
    ));
    let info_path = logdir.join("run-info.txt");
    crate::util::write_atomic(&info_path, info.as_bytes())
        .map_err(|e| format!("cannot write run-info.txt: {e}"))?;
    let stderr_path = logdir.join("qemu-stderr.log");
    let mut c = bundled(here, "qemu-kvm")?;
    c.args(&argv[1..])
        .current_dir(rundir)
        .stderr(log_file(&stderr_path)?);
    if !j.shell {
        c.stdin(Stdio::null());
    }
    let qrc = run_qemu(c, j.timeout)?;
    drop(children);
    let status = std::fs::read_to_string(logdir.join("status")).unwrap_or_default();
    let rc = if qrc == TIMED_OUT {
        TIMED_OUT
    } else {
        guest_exit(&status).unwrap_or(NO_STATUS)
    };
    let mut f = OpenOptions::new()
        .append(true)
        .open(&info_path)
        .map_err(|e| format!("cannot append to {}: {e}", info_path.display()))?;
    let _ = writeln!(f, "end: {} qemu_exit={qrc} job_exit={rc}", now());
    let qerr = std::fs::read_to_string(&stderr_path).unwrap_or_default();
    for l in qerr.lines() {
        let _ = writeln!(std::io::stderr(), "qemu: {l}");
    }
    say(&format!("exit {rc} (logs: {})", logdir.display()));
    Ok(rc)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_cpu_model_is_enforced_and_never_a_passthrough() {
        assert_eq!(cpu_problem(DEFAULT_CPU), None);
        assert!(cpu_problem("Icelake-Server-v7").is_some());
        assert!(cpu_problem("Icelake-Server-v7,enforced").is_some());
        assert!(cpu_problem("host,enforce").is_some());
        assert!(cpu_problem("max,enforce").is_some());
        assert_eq!(cpu_problem("enforce"), None);
    }

    #[test]
    fn the_admission_argument_takes_a_lowercase_sha256_only() {
        let d = "a".repeat(64);
        assert_eq!(admission_argument(&d), Some(format!("kb.admission={d}")));
        assert_eq!(admission_argument(&"A".repeat(64)), None);
        assert_eq!(admission_argument(&"a".repeat(63)), None);
        assert_eq!(admission_argument(""), None);
    }

    #[test]
    fn the_guest_exit_is_the_last_status_line() {
        assert_eq!(guest_exit("boot\nKB_EXIT=3\nKB_EXIT=0 done\n"), Some(0));
        assert_eq!(guest_exit("KB_EXIT=120\r\n"), Some(120));
        assert_eq!(guest_exit("KB_EXIT=\nnothing\n"), None);
    }

    #[test]
    fn a_path_is_visible_inside_a_share_or_under_the_host_root() {
        let s = vec![PathBuf::from("/a/b")];
        assert!(visible(Path::new("/a/b/c"), Path::new("/x"), &s));
        assert!(!visible(Path::new("/a/bc"), Path::new("/x"), &s));
        assert!(visible(Path::new("/q"), Path::new("/"), &s));
    }

    #[test]
    fn a_share_with_a_separator_in_its_path_is_refused() {
        let d = tempfile::tempdir().unwrap();
        let bad = d.path().join("a,b");
        std::fs::create_dir(&bad).unwrap();
        assert!(canon(&bad).unwrap_err().contains("unsupported character"));
        assert!(canon(&d.path().join("missing")).is_err());
        assert!(canon(d.path()).is_ok());
    }

    #[test]
    fn a_share_inside_another_is_dropped_and_the_order_is_kept() {
        let collapsed = collapse_shares(vec![
            PathBuf::from("/a/b/job-1"),
            PathBuf::from("/a/bc"),
            PathBuf::from("/a/b"),
            PathBuf::from("/a/b/job-2"),
            PathBuf::from("/a/bc"),
        ]);
        assert_eq!(
            collapsed,
            vec![PathBuf::from("/a/bc"), PathBuf::from("/a/b")]
        );
    }

    #[test]
    fn a_writable_share_cannot_be_an_ancestor_of_the_first_share() {
        let err = collapse_rw_shares(vec![
            PathBuf::from("/a/prefix"),
            PathBuf::from("/b/logs"),
            PathBuf::from("/a"),
        ])
        .unwrap_err();
        assert!(err.contains("ancestor"));

        let kept = collapse_rw_shares(vec![
            PathBuf::from("/a/prefix"),
            PathBuf::from("/a/prefix/sub"),
            PathBuf::from("/b/logs"),
            PathBuf::from("/a/prefix2"),
            PathBuf::from("/c/work"),
        ])
        .unwrap();
        assert_eq!(
            kept,
            vec![
                PathBuf::from("/a/prefix"),
                PathBuf::from("/b/logs"),
                PathBuf::from("/a/prefix2"),
                PathBuf::from("/c/work"),
            ]
        );
    }
}

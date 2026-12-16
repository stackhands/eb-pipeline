//! The inside of an `exec kvm` guest: the initramfs `exec kvm` boots, the
//! PID 1 that eb-pipeline becomes in it, and the job spec it runs as the
//! build user. No shell runs at any step.
//!
//! Kernel command line keys (written by `exec kvm`):
//!
//! | key | meaning |
//! |---|---|
//! | `kb.uid=` `kb.gid=` `kb.groups=g1,g2` | build identity, numeric |
//! | `kb.user=NAME` | `USER`/`LOGNAME` for the job |
//! | `kb.job=/abs/path` | the job spec (JSON, [`JobSpec`]) |
//! | `kb.cwd=/abs/path` `kb.home=/abs/path` | working directory and `HOME` |
//! | `kb.share=TAG:ro\|rw:/abs/path` | a virtiofs share at the same path |
//! | `kb.root=TAG` | the read-only root share (default `r0`) |
//! | `kb.view=/abs/dir` | a tmpfs over that directory of the root |
//! | `kb.link=/abs/path:/abs/target` | a symbolic link inside the view |
//! | `kb.identity=/abs/dir` | `passwd`, `group`, `hosts` bound over `/etc` |

use std::collections::BTreeMap;
use std::ffi::{CString, OsStr};
use std::io::Write;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// The job's status when the guest fails before the job runs.
pub const GUEST_INIT: i32 = 120;
/// The status when the job's working directory cannot be entered.
pub const NO_CWD: i32 = 121;
/// The status when the job's program cannot be started.
pub const NO_EXEC: i32 = 127;

const SCHEMA: &str = "eb-pipeline-guest-job-1";
const NEWROOT: &str = "/newroot";
const MODULE_ORDER: &str = "lib/modules/order";

// ---------------------------------------------------------------- initramfs

/// One newc archive member.
fn cpio_entry(out: &mut Vec<u8>, ino: u32, name: &str, mode: u32, rdev: (u32, u32), data: &[u8]) {
    let namesize = name.len() + 1;
    let header = format!(
        "070701{ino:08x}{mode:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{namesize:08x}{:08x}",
        0, 0, 1, 0, data.len(), 0, 0, rdev.0, rdev.1, 0
    );
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(name.as_bytes());
    out.push(0);
    while !out.len().is_multiple_of(4) {
        out.push(0);
    }
    out.extend_from_slice(data);
    while !out.len().is_multiple_of(4) {
        out.push(0);
    }
}

/// The initramfs of a guest: `/init` (INIT, eb-pipeline itself), the console
/// node, the mount points, and the kernel MODULES in the order they load.
pub fn initramfs(init: &[u8], modules: &[(String, Vec<u8>)]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut ino = 1;
    let mut next = || {
        ino += 1;
        ino
    };
    for dir in [".", "dev", "proc", "sys", "newroot", "lib", "lib/modules"] {
        cpio_entry(&mut out, next(), dir, 0o040755, (0, 0), &[]);
    }
    cpio_entry(&mut out, next(), "dev/console", 0o020600, (5, 1), &[]);
    cpio_entry(&mut out, next(), "init", 0o100755, (0, 0), init);
    let mut order = String::new();
    for (name, data) in modules {
        cpio_entry(
            &mut out,
            next(),
            &format!("lib/modules/{name}"),
            0o100644,
            (0, 0),
            data,
        );
        order.push_str(name);
        order.push('\n');
    }
    cpio_entry(
        &mut out,
        next(),
        MODULE_ORDER,
        0o100644,
        (0, 0),
        order.as_bytes(),
    );
    cpio_entry(&mut out, 0, "TRAILER!!!", 0, (0, 0), &[]);
    out
}

/// The kernel modules of a runtime's `guest/modules`: `order` names them in
/// load order when present, otherwise every `.ko` loads in name order.
pub fn runtime_modules(dir: &Path) -> Result<Vec<(String, Vec<u8>)>, String> {
    let read = |name: &str| {
        std::fs::read(dir.join(name)).map_err(|e| format!("{}: {e}", dir.join(name).display()))
    };
    let names: Vec<String> = match std::fs::read_to_string(dir.join("order")) {
        Ok(text) => text
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(String::from)
            .collect(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let mut v: Vec<String> = match std::fs::read_dir(dir) {
                Ok(rd) => rd
                    .filter_map(Result::ok)
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|n| n.ends_with(".ko"))
                    .collect(),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
                Err(e) => return Err(format!("{}: {e}", dir.display())),
            };
            // fuse before virtiofs, which needs it.
            v.sort_by_key(|n| (n != "fuse.ko", n.clone()));
            v
        }
        Err(e) => return Err(format!("{}: {e}", dir.join("order").display())),
    };
    let mut out = Vec::new();
    for n in names {
        if n.contains('/') || !n.ends_with(".ko") {
            return Err(format!(
                "module name {n:?} in {} is not a file name",
                dir.display()
            ));
        }
        let data = read(&n)?;
        out.push((n, data));
    }
    Ok(out)
}

/// True when B is a 64-bit little-endian ELF with no program interpreter,
/// that is one the guest's initramfs can start as PID 1 without a loader.
pub fn static_elf(b: &[u8]) -> bool {
    if b.len() < 64 || &b[..4] != b"\x7fELF" || b[4] != 2 || b[5] != 1 {
        return false;
    }
    let u16_at = |o: usize| u16::from_le_bytes([b[o], b[o + 1]]) as usize;
    let Ok(phoff) = usize::try_from(u64::from_le_bytes(b[32..40].try_into().unwrap_or_default()))
    else {
        return false;
    };
    let (size, count) = (u16_at(54), u16_at(56));
    (0..count).all(|i| {
        let o = phoff.saturating_add(i.saturating_mul(size));
        o.checked_add(4).is_some_and(|e| e <= b.len())
            && u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]]) != 3
    })
}

// ---------------------------------------------------------------- job spec

/// What the guest runs as the build user, in order: the environment, each
/// check (any nonzero status stops the job with [`GUEST_INIT`]), the
/// directories, the working directory, then `argv` replaces the process.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobSpec {
    /// The spec format; it must be the one this build reads.
    pub schema: String,
    /// Variables set on top of the guest's base environment.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    /// Programs run before the job, each an absolute argv.
    #[serde(default)]
    pub checks: Vec<Vec<String>>,
    /// Absolute directories created before the job.
    #[serde(default)]
    pub mkdirs: Vec<PathBuf>,
    /// The absolute working directory of the job.
    pub cwd: PathBuf,
    /// The job: an absolute program and its arguments.
    pub argv: Vec<String>,
}

fn say(msg: &str) {
    let _ = writeln!(std::io::stderr(), "guest: {msg}");
}

/// Read and check a job spec.
pub fn read_spec(path: &Path) -> Result<JobSpec, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let spec: JobSpec =
        serde_json::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
    if spec.schema != SCHEMA {
        return Err(format!(
            "{}: schema {:?}, not {SCHEMA}",
            path.display(),
            spec.schema
        ));
    }
    let absolute = |p: &str| p.starts_with('/');
    if spec.argv.is_empty() || !absolute(&spec.argv[0]) {
        return Err("the job argv must start with an absolute program".into());
    }
    if spec.checks.iter().any(|c| c.is_empty() || !absolute(&c[0])) {
        return Err("each check must start with an absolute program".into());
    }
    if !spec.cwd.is_absolute() || spec.mkdirs.iter().any(|d| !d.is_absolute()) {
        return Err("the working directory and the directories must be absolute".into());
    }
    if spec
        .env
        .keys()
        .any(|k| k.is_empty() || k.contains('=') || k.contains('\0'))
    {
        return Err("an environment name is empty or holds = or NUL".into());
    }
    Ok(spec)
}

/// Run SPEC with BASE as the starting environment: returns only on failure,
/// with the status the job ends with.
pub fn run_spec(spec: &JobSpec, base: &BTreeMap<String, String>) -> i32 {
    let mut env = base.clone();
    env.extend(spec.env.iter().map(|(k, v)| (k.clone(), v.clone())));
    for check in &spec.checks {
        let status = std::process::Command::new(&check[0])
            .args(&check[1..])
            .env_clear()
            .envs(&env)
            .status();
        match status {
            Ok(s) if s.success() => {}
            Ok(s) => {
                say(&format!("check {} failed: {s}", check[0]));
                return GUEST_INIT;
            }
            Err(e) => {
                say(&format!("check {}: {e}", check[0]));
                return GUEST_INIT;
            }
        }
    }
    for dir in &spec.mkdirs {
        if let Err(e) = std::fs::create_dir_all(dir) {
            say(&format!("{}: {e}", dir.display()));
            return GUEST_INIT;
        }
    }
    if let Err(e) = std::env::set_current_dir(&spec.cwd) {
        say(&format!("cd {}: {e}", spec.cwd.display()));
        return GUEST_INIT;
    }
    use std::os::unix::process::CommandExt;
    let e = std::process::Command::new(&spec.argv[0])
        .args(&spec.argv[1..])
        .env_clear()
        .envs(&env)
        .exec();
    say(&format!("{}: {e}", spec.argv[0]));
    NO_EXEC
}

/// `exec guest-job SPEC`: run a job spec in this process's environment.
pub fn guest_job(path: &Path) -> i32 {
    match read_spec(path) {
        Ok(spec) => {
            let base: BTreeMap<String, String> = std::env::vars().collect();
            run_spec(&spec, &base)
        }
        Err(e) => {
            say(&e);
            crate::exit::REFUSED
        }
    }
}

/// `exec guest-home SELECTED VERIFIED`: check the private home the host
/// selected for this guest job (identity, real mount flags, permissions and a
/// durable write), and record what was verified in VERIFIED.
pub fn guest_home(selected: &Path, verified: &Path) -> i32 {
    match verify_home(selected, verified, &|k| std::env::var(k).ok()) {
        Ok(v) => {
            let line = format!("GUEST_HOME_VERIFIED {v}\n");
            if crate::util::write_stdout_checked(line.as_bytes()).is_err() {
                return GUEST_INIT;
            }
            0
        }
        Err(e) => {
            let _ = writeln!(std::io::stderr(), "guest home: {e}");
            GUEST_INIT
        }
    }
}

fn passwd_home(uid: u32) -> Option<String> {
    // SAFETY: getpwuid returns NULL or a pointer valid until the next call.
    unsafe {
        let pw = libc::getpwuid(uid);
        if pw.is_null() || (*pw).pw_dir.is_null() {
            return None;
        }
        Some(
            std::ffi::CStr::from_ptr((*pw).pw_dir)
                .to_string_lossy()
                .into_owned(),
        )
    }
}

fn read_only(p: &Path) -> Result<bool, String> {
    let c = cstr(p);
    // SAFETY: a valid path and a zeroed buffer.
    unsafe {
        let mut st: libc::statvfs = std::mem::zeroed();
        if libc::statvfs(c.as_ptr(), &mut st) != 0 {
            return Err(format!("{}: {}", p.display(), errno()));
        }
        Ok(st.f_flag & libc::ST_RDONLY != 0)
    }
}

fn write_private(p: &Path, data: &[u8]) -> Result<(), String> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(p)
        .map_err(|e| format!("{}: {e}", p.display()))?;
    f.write_all(data)
        .map_err(|e| format!("{}: {e}", p.display()))?;
    f.sync_all().map_err(|e| format!("{}: {e}", p.display()))?;
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("{}: {e}", p.display()))
}

fn verify_home(
    selected: &Path,
    verified: &Path,
    env: &dyn Fn(&str) -> Option<String>,
) -> Result<serde_json::Value, String> {
    let need = |ok: bool, msg: &str| if ok { Ok(()) } else { Err(msg.to_string()) };
    let text =
        std::fs::read_to_string(selected).map_err(|e| format!("{}: {e}", selected.display()))?;
    let sel: serde_json::Map<String, serde_json::Value> =
        serde_json::from_str(&text).map_err(|e| format!("{}: {e}", selected.display()))?;
    let field = |k: &str| sel.get(k).ok_or_else(|| format!("selection has no {k}"));
    // SAFETY: no arguments.
    let uid = unsafe { libc::getuid() };
    let home = PathBuf::from(
        field("guest_home")?
            .as_str()
            .ok_or("guest_home is not a path")?,
    );
    let host = PathBuf::from(
        field("host_home")?
            .as_str()
            .ok_or("host_home is not a path")?,
    );
    let job = field("job")?.as_str().ok_or("job is not text")?.to_string();
    need(
        field("uid")?.as_u64() == Some(u64::from(uid))
            && env("SLURM_JOB_ID").as_deref() == Some(job.as_str()),
        "guest home selection identity mismatch",
    )?;
    need(
        field("mode")?.as_str() == Some("0700")
            && field("host_home_readonly_required")? == &serde_json::Value::Bool(true),
        "guest home selection must require private permissions and a read-only real home",
    )?;
    let home_s = home.to_string_lossy().into_owned();
    need(
        env("HOME").as_deref() == Some(home_s.as_str()),
        "HOME differs from the selected guest home",
    )?;
    let pw = passwd_home(uid);
    need(
        pw.as_deref() == Some(home_s.as_str()),
        "passwd home differs from HOME",
    )?;
    let meta = std::fs::symlink_metadata(&home);
    need(
        home.is_absolute()
            && meta.as_ref().is_ok_and(|m| m.is_dir())
            && std::fs::canonicalize(&home).ok().as_deref() == Some(home.as_path()),
        "guest home must be a real directory without aliases",
    )?;
    use std::os::unix::fs::MetadataExt;
    let m = meta.map_err(|e| e.to_string())?;
    need(
        m.uid() == uid && m.mode() & 0o7777 == 0o700,
        "guest home must be owned by the guest UID with mode 0700",
    )?;
    need(
        host.is_absolute() && host.is_dir() && host != home,
        "guest home must differ from the real host home",
    )?;
    need(read_only(&host)?, "real host home is not mounted read-only")?;
    need(!read_only(&home)?, "guest home is mounted read-only")?;
    let probe = home.join(".private-home-writable");
    write_private(&probe, format!("job={job}\n").as_bytes())?;
    let mut out = sel.clone();
    out.insert("guest_home_writable".into(), true.into());
    out.insert("host_home_readonly".into(), true.into());
    out.insert("passwd_home".into(), pw.unwrap_or_default().into());
    out.insert(
        "write_probe".into(),
        probe.to_string_lossy().into_owned().into(),
    );
    let v = serde_json::Value::Object(out);
    write_private(verified, format!("{v}\n").as_bytes())?;
    Ok(v)
}

// ---------------------------------------------------------------- kernel command line

/// The guest's parameters, from the kernel command line.
#[derive(Debug, Default, PartialEq)]
pub struct Params {
    /// `kb.uid`: the build user's uid.
    pub uid: u32,
    /// `kb.gid`: the build user's primary gid.
    pub gid: u32,
    /// `kb.groups`: the user's supplementary gids.
    pub groups: Vec<u32>,
    /// `kb.user`: the build user's name.
    pub user: String,
    /// `kb.job`: the job spec, an absolute path inside the guest.
    pub job: PathBuf,
    /// `kb.cwd`: the job's absolute working directory.
    pub cwd: PathBuf,
    /// `kb.home`: the build user's home.
    pub home: PathBuf,
    /// `kb.root`: the virtiofs tag mounted read-only as the root.
    pub root: String,
    /// `kb.share`: each extra share as tag, read-only, and mount point.
    pub shares: Vec<(String, bool, PathBuf)>,
    /// `kb.view`: a directory replaced by a tmpfs of links.
    pub view: Option<PathBuf>,
    /// `kb.link`: each link in the view and its target.
    pub links: Vec<(PathBuf, PathBuf)>,
    /// `kb.identity`: a directory with the passwd, group and hosts files to use.
    pub identity: Option<PathBuf>,
}

fn abs(key: &str, v: &str) -> Result<PathBuf, String> {
    if v.starts_with('/') && !v.split('/').any(|c| c == "..") {
        Ok(PathBuf::from(v))
    } else {
        Err(format!(
            "{key} must be an absolute path without .., not {v:?}"
        ))
    }
}

fn id(key: &str, v: &str) -> Result<u32, String> {
    match v.parse::<u32>() {
        Ok(n) if n != 0 && v.bytes().all(|b| b.is_ascii_digit()) => Ok(n),
        _ => Err(format!("{key} must be a non-zero numeric id, not {v:?}")),
    }
}

/// Parse the `kb.` words of a kernel command line.
pub fn parse_cmdline(line: &str) -> Result<Params, String> {
    let mut p = Params {
        root: "r0".into(),
        ..Params::default()
    };
    let (mut uid, mut gid, mut job) = (None, None, None);
    let (mut cwd, mut home) = (None, None);
    for w in line.split_ascii_whitespace() {
        let Some((k, v)) = w.split_once('=') else {
            continue;
        };
        match k {
            "kb.uid" => uid = Some(id(k, v)?),
            "kb.gid" => gid = Some(id(k, v)?),
            "kb.groups" => {
                p.groups = v
                    .split(',')
                    .filter(|g| !g.is_empty())
                    .map(|g| g.parse::<u32>().map_err(|_| format!("kb.groups: {g:?}")))
                    .collect::<Result<_, _>>()?
            }
            "kb.user" => p.user = v.to_string(),
            "kb.job" => job = Some(abs(k, v)?),
            "kb.cwd" => cwd = Some(abs(k, v)?),
            "kb.home" => home = Some(abs(k, v)?),
            "kb.root" => p.root = v.to_string(),
            "kb.view" => p.view = Some(abs(k, v)?),
            "kb.identity" => p.identity = Some(abs(k, v)?),
            "kb.link" => {
                let (l, t) = v.split_once(':').ok_or("kb.link needs PATH:TARGET")?;
                p.links.push((abs(k, l)?, abs(k, t)?));
            }
            "kb.share" => {
                let mut it = v.splitn(3, ':');
                let (tag, mode, path) = (it.next(), it.next(), it.next());
                let (Some(tag), Some(mode), Some(path)) = (tag, mode, path) else {
                    return Err(format!("kb.share {v:?} is not TAG:MODE:PATH"));
                };
                let readonly = match mode {
                    "ro" => true,
                    "rw" => false,
                    _ => return Err(format!("kb.share {v:?}: mode must be ro or rw")),
                };
                p.shares.push((tag.to_string(), readonly, abs(k, path)?));
            }
            _ => {}
        }
    }
    p.uid = uid.ok_or("no kb.uid")?;
    p.gid = gid.ok_or("no kb.gid")?;
    p.job = job.ok_or("no kb.job")?;
    p.home = home.unwrap_or_else(|| PathBuf::from("/tmp"));
    p.cwd = cwd.unwrap_or_else(|| p.home.clone());
    if p.user.is_empty() {
        p.user = format!("uid{}", p.uid);
    }
    if let Some(view) = &p.view {
        if p.links
            .iter()
            .any(|(l, _)| l.parent() != Some(view.as_path()))
        {
            return Err("every kb.link must name an entry of kb.view".into());
        }
    } else if !p.links.is_empty() {
        return Err("kb.link needs kb.view".into());
    }
    Ok(p)
}

// ---------------------------------------------------------------- PID 1

fn cstr(p: impl AsRef<OsStr>) -> CString {
    CString::new(p.as_ref().as_bytes()).unwrap_or_default()
}

fn errno() -> std::io::Error {
    std::io::Error::last_os_error()
}

fn mount(
    src: &str,
    target: &Path,
    fstype: &str,
    flags: libc::c_ulong,
    data: &str,
) -> Result<(), String> {
    let (s, t, f, d) = (cstr(src), cstr(target), cstr(fstype), cstr(data));
    // SAFETY: valid NUL-terminated strings for the duration of the call.
    let rc = unsafe {
        libc::mount(
            s.as_ptr(),
            t.as_ptr(),
            f.as_ptr(),
            flags,
            if data.is_empty() {
                std::ptr::null()
            } else {
                d.as_ptr().cast()
            },
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(format!(
            "mount {fstype} {src} on {}: {}",
            target.display(),
            errno()
        ))
    }
}

fn log(msg: &str) {
    let _ = writeln!(std::io::stdout(), "[kb-init] {msg}");
}

/// Write the job status to the status port, unmount the shares and power off.
fn finish(rc: i32) -> ! {
    log(&format!("job exit status: {rc}"));
    if let Ok(mut f) = std::fs::OpenOptions::new().write(true).open("/dev/ttyS1") {
        let _ = writeln!(f, "KB_EXIT={rc}");
        let _ = f.flush();
    }
    // SAFETY: no arguments.
    unsafe { libc::sync() };
    let mounts = std::fs::read_to_string("/proc/mounts").unwrap_or_default();
    let mut virtiofs: Vec<&str> = mounts
        .lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split(' ').collect();
            (f.len() > 2 && f[2] == "virtiofs").then(|| f[1])
        })
        .collect();
    virtiofs.sort_unstable();
    for m in virtiofs.iter().rev() {
        let c = cstr(m);
        // SAFETY: valid path string.
        unsafe {
            if libc::umount2(c.as_ptr(), 0) != 0 {
                libc::umount2(c.as_ptr(), libc::MNT_DETACH);
            }
        }
    }
    // SAFETY: PID 1 powering the guest off.
    unsafe { libc::reboot(libc::RB_POWER_OFF) };
    loop {
        std::thread::sleep(std::time::Duration::from_secs(5));
    }
}

fn fail(msg: &str) -> ! {
    log(&format!("ERROR: {msg}"));
    finish(GUEST_INIT)
}

fn load_modules() -> Result<(), String> {
    let order = std::fs::read_to_string(format!("/{MODULE_ORDER}")).unwrap_or_default();
    for name in order.lines().filter(|l| !l.is_empty()) {
        let path = format!("/lib/modules/{name}");
        let f = std::fs::File::open(&path).map_err(|e| format!("{path}: {e}"))?;
        use std::os::fd::AsRawFd;
        let empty = c"";
        // SAFETY: an open module file and an empty parameter string.
        let rc = unsafe { libc::syscall(libc::SYS_finit_module, f.as_raw_fd(), empty.as_ptr(), 0) };
        if rc != 0 && errno().raw_os_error() != Some(libc::EEXIST) {
            return Err(format!("insmod {name}: {}", errno()));
        }
    }
    Ok(())
}

/// Bring the loopback interface up as 127.0.0.1/8.
fn loopback_up() {
    // SAFETY: plain socket and ioctl calls on a zeroed ifreq.
    unsafe {
        let s = libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0);
        if s < 0 {
            return;
        }
        let mut req: libc::ifreq = std::mem::zeroed();
        for (i, b) in b"lo".iter().enumerate() {
            req.ifr_name[i] = *b as libc::c_char;
        }
        let addr = |a: [u8; 4]| {
            let mut sa: libc::sockaddr_in = std::mem::zeroed();
            sa.sin_family = libc::AF_INET as libc::sa_family_t;
            sa.sin_addr.s_addr = u32::from_ne_bytes(a);
            sa
        };
        let set = |req: &mut libc::ifreq, sa: libc::sockaddr_in| {
            std::ptr::copy_nonoverlapping(
                (&sa as *const libc::sockaddr_in).cast::<u8>(),
                &mut req.ifr_ifru as *mut _ as *mut u8,
                std::mem::size_of::<libc::sockaddr_in>(),
            );
        };
        set(&mut req, addr([127, 0, 0, 1]));
        libc::ioctl(s, libc::SIOCSIFADDR as _, &req);
        set(&mut req, addr([255, 0, 0, 0]));
        libc::ioctl(s, libc::SIOCSIFNETMASK as _, &req);
        if libc::ioctl(s, libc::SIOCGIFFLAGS as _, &mut req) == 0 {
            req.ifr_ifru.ifru_flags |= (libc::IFF_UP | libc::IFF_RUNNING) as libc::c_short;
            libc::ioctl(s, libc::SIOCSIFFLAGS as _, &req);
        }
        libc::close(s);
    }
}

fn symlink(target: &Path, link: &Path) -> Result<(), String> {
    let _ = std::fs::remove_file(link);
    std::os::unix::fs::symlink(target, link)
        .map_err(|e| format!("{} -> {}: {e}", link.display(), target.display()))
}

/// Mount the guest's filesystem tree under NEWROOT.
fn assemble(p: &Params) -> Result<(), String> {
    let r = Path::new(NEWROOT);
    let at = |q: &Path| r.join(q.strip_prefix("/").unwrap_or(q));
    let (nodev, nosuid, rdonly) = (libc::MS_NODEV, libc::MS_NOSUID, libc::MS_RDONLY);
    mount(&p.root, r, "virtiofs", rdonly | nodev, "")
        .map_err(|e| format!("cannot mount root share {:?}: {e}", p.root))?;
    if let Some(view) = &p.view {
        mount("tmpfs", &at(view), "tmpfs", nodev | nosuid, "mode=755")?;
        for (link, target) in &p.links {
            symlink(target, &at(link))?;
            log(&format!("view {} -> {}", link.display(), target.display()));
        }
    }
    for (tag, readonly, path) in &p.shares {
        let target = at(path);
        if !target.is_dir() {
            return Err(format!(
                "mountpoint {} does not exist in the read-only root",
                path.display()
            ));
        }
        let ro = if *readonly { rdonly } else { 0 };
        mount(tag, &target, "virtiofs", ro | nodev | nosuid, "")?;
        log(&format!(
            "share {tag} -> {} ({})",
            path.display(),
            if *readonly { "ro" } else { "rw" }
        ));
    }
    mount("proc", &r.join("proc"), "proc", 0, "")?;
    mount("sysfs", &r.join("sys"), "sysfs", 0, "")?;
    mount("devtmpfs", &r.join("dev"), "devtmpfs", 0, "")?;
    for d in ["dev/pts", "dev/shm"] {
        let _ = std::fs::create_dir_all(r.join(d));
    }
    for (name, target) in [
        ("fd", "/proc/self/fd"),
        ("stdin", "/proc/self/fd/0"),
        ("stdout", "/proc/self/fd/1"),
        ("stderr", "/proc/self/fd/2"),
    ] {
        symlink(Path::new(target), &r.join("dev").join(name))?;
    }
    mount(
        "devpts",
        &r.join("dev/pts"),
        "devpts",
        0,
        "gid=5,mode=620,ptmxmode=666",
    )?;
    mount(
        "tmpfs",
        &r.join("dev/shm"),
        "tmpfs",
        nosuid | nodev,
        "mode=1777",
    )?;
    for d in ["tmp", "var/tmp", "run"] {
        if r.join(d).is_dir() {
            mount("tmpfs", &r.join(d), "tmpfs", nosuid | nodev, "mode=1777")?;
        }
    }
    if let Some(identity) = &p.identity {
        for file in ["passwd", "group", "hosts"] {
            let text = std::fs::read(at(identity).join(file))
                .map_err(|e| format!("identity file {file}: {e}"))?;
            let copy = PathBuf::from(format!("/kb-{file}"));
            let mut f = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&copy)
                .map_err(|e| format!("identity copy: {e}"))?;
            f.write_all(&text)
                .map_err(|e| format!("identity copy: {e}"))?;
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&copy, std::fs::Permissions::from_mode(0o644))
                .map_err(|e| format!("identity permissions: {e}"))?;
            mount(
                &copy.to_string_lossy(),
                &r.join("etc").join(file),
                "",
                libc::MS_BIND,
                "",
            )?;
        }
    }
    Ok(())
}

#[repr(C)]
struct CapHeader {
    version: u32,
    pid: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct CapData {
    effective: u32,
    permitted: u32,
    inheritable: u32,
}

/// In the forked child: enter the root, give up every privilege, become the
/// build user and run the job spec. Never returns.
fn become_job(p: &Params) -> ! {
    let code = (|| -> Result<i32, String> {
        let root = cstr(NEWROOT);
        // SAFETY: plain system calls with valid arguments; this is the child.
        unsafe {
            let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDONLY);
            if null >= 0 {
                libc::dup2(null, 0);
            }
            if libc::chroot(root.as_ptr()) != 0 || libc::chdir(c"/".as_ptr()) != 0 {
                return Err(format!("chroot: {}", errno()));
            }
            let last: libc::c_ulong = std::fs::read_to_string("/proc/sys/kernel/cap_last_cap")
                .ok()
                .and_then(|s| s.trim().parse().ok())
                .unwrap_or(63);
            for cap in 0..=last {
                libc::prctl(libc::PR_CAPBSET_DROP, cap, 0, 0, 0);
            }
            libc::prctl(
                libc::PR_CAP_AMBIENT,
                libc::PR_CAP_AMBIENT_CLEAR_ALL,
                0,
                0,
                0,
            );
            let groups: Vec<libc::gid_t> = p.groups.clone();
            if libc::setgroups(groups.len(), groups.as_ptr()) != 0 {
                return Err(format!("setgroups: {}", errno()));
            }
            if libc::setresgid(p.gid, p.gid, p.gid) != 0
                || libc::setresuid(p.uid, p.uid, p.uid) != 0
            {
                return Err(format!("set ids: {}", errno()));
            }
            let mut header = CapHeader {
                version: 0x2008_0522,
                pid: 0,
            };
            let data = [CapData::default(); 2];
            if libc::syscall(libc::SYS_capset, &mut header, data.as_ptr()) != 0 {
                return Err(format!("capset: {}", errno()));
            }
            if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
                return Err(format!("no_new_privs: {}", errno()));
            }
        }
        if std::env::set_current_dir(&p.cwd).is_err() {
            return Ok(NO_CWD);
        }
        let spec = read_spec(&p.job)?;
        let mut base = BTreeMap::new();
        for (k, v) in [
            ("HOME", p.home.to_string_lossy().into_owned()),
            ("USER", p.user.clone()),
            ("LOGNAME", p.user.clone()),
            ("LANG", "C.UTF-8".into()),
            ("TERM", "dumb".into()),
            (
                "PATH",
                "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin".into(),
            ),
            ("KB_GUEST", "1".into()),
            ("KB_JOB", p.job.to_string_lossy().into_owned()),
        ] {
            base.insert(k.to_string(), v);
        }
        Ok(run_spec(&spec, &base))
    })();
    let code = code.unwrap_or_else(|e| {
        log(&format!("ERROR: {e}"));
        GUEST_INIT
    });
    // SAFETY: leaving the child without running PID 1's destructors.
    unsafe { libc::_exit(code) }
}

/// PID 1 of the guest. Never returns.
pub fn pid1() -> ! {
    for (fstype, dir) in [("proc", "/proc"), ("sysfs", "/sys"), ("devtmpfs", "/dev")] {
        let _ = mount(fstype, Path::new(dir), fstype, 0, "");
    }
    // SAFETY: plain open/dup2 of the console onto the standard descriptors.
    unsafe {
        let c = libc::open(c"/dev/console".as_ptr(), libc::O_RDWR);
        if c >= 0 {
            for fd in 0..3 {
                libc::dup2(c, fd);
            }
        }
    }
    let line = std::fs::read_to_string("/proc/cmdline").unwrap_or_default();
    let p = parse_cmdline(&line).unwrap_or_else(|e| fail(&e));
    let release = std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    // SAFETY: no arguments.
    let cpus = unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) };
    let mem = std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|m| {
            m.lines()
                .next()
                .map(|l| l.split_whitespace().nth(1).unwrap_or("?").to_string())
        })
        .unwrap_or_default();
    log(&format!("kernel {}, {cpus} vCPU, {mem} kB", release.trim()));
    load_modules().unwrap_or_else(|e| fail(&e));
    assemble(&p).unwrap_or_else(|e| fail(&e));
    loopback_up();
    // SAFETY: a valid name and its length.
    unsafe { libc::sethostname(c"kb-guest".as_ptr(), 8) };
    let limit = libc::rlimit {
        rlim_cur: 65536,
        rlim_max: 65536,
    };
    // SAFETY: a valid rlimit.
    unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) };
    if !Path::new(NEWROOT)
        .join(p.job.strip_prefix("/").unwrap_or(&p.job))
        .is_file()
    {
        fail(&format!(
            "job spec {} not visible in the guest",
            p.job.display()
        ));
    }
    log(&format!(
        "running {} as uid={} gid={} groups={:?} cwd={}",
        p.job.display(),
        p.uid,
        p.gid,
        p.groups,
        p.cwd.display()
    ));
    let _ = std::io::stdout().flush();
    // SAFETY: fork in a single-threaded PID 1.
    let child = unsafe { libc::fork() };
    if child < 0 {
        fail(&format!("fork: {}", errno()));
    }
    if child == 0 {
        become_job(&p);
    }
    // PID 1 reaps every orphan until the job itself ends.
    loop {
        let mut status = 0;
        // SAFETY: a valid status pointer.
        let pid = unsafe { libc::waitpid(-1, &mut status, 0) };
        if pid == child {
            let rc = if libc::WIFEXITED(status) {
                libc::WEXITSTATUS(status)
            } else {
                128 + libc::WTERMSIG(status)
            };
            finish(rc);
        }
        if pid < 0 && errno().raw_os_error() == Some(libc::ECHILD) {
            finish(GUEST_INIT);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_command_line_names_the_job_and_its_shares() {
        let p = parse_cmdline(
            "console=ttyS0 kb.uid=1001 kb.gid=1002 kb.groups=1002,30 kb.user=jenkins kb.job=/w/job.json \
             kb.cwd=/w kb.home=/h kb.share=s1:ro:/cvmfs kb.share=s2:rw:/w kb.view=/sw \
             kb.link=/sw/arch:/gpfs/arch kb.identity=/w/identity",
        )
        .unwrap();
        assert_eq!(
            (p.uid, p.gid, p.groups.clone()),
            (1001, 1002, vec![1002, 30])
        );
        assert_eq!(p.job, PathBuf::from("/w/job.json"));
        assert_eq!(
            p.shares,
            vec![
                ("s1".into(), true, PathBuf::from("/cvmfs")),
                ("s2".into(), false, PathBuf::from("/w")),
            ]
        );
        assert_eq!(
            p.links,
            vec![(PathBuf::from("/sw/arch"), PathBuf::from("/gpfs/arch"))]
        );
        assert_eq!(p.root, "r0");
    }

    #[test]
    fn root_ids_relative_paths_and_stray_links_are_refused() {
        for bad in [
            "kb.uid=0 kb.gid=5 kb.job=/j",
            "kb.uid=5 kb.gid=5 kb.job=j",
            "kb.uid=5 kb.gid=5 kb.job=/a/../j",
            "kb.uid=5 kb.gid=5 kb.job=/j kb.share=s:rx:/p",
            "kb.uid=5 kb.gid=5 kb.job=/j kb.link=/sw/a:/t",
            "kb.uid=5 kb.gid=5 kb.job=/j kb.view=/sw kb.link=/other/a:/t",
            "kb.gid=5 kb.job=/j",
        ] {
            assert!(parse_cmdline(bad).is_err(), "{bad}");
        }
        let p = parse_cmdline("kb.uid=5 kb.gid=6 kb.job=/j").unwrap();
        assert_eq!(
            (p.user.as_str(), p.home.as_path(), p.cwd.as_path()),
            ("uid5", Path::new("/tmp"), Path::new("/tmp"))
        );
    }

    #[test]
    fn the_initramfs_is_a_newc_archive_with_init_first_and_the_module_order() {
        let a = initramfs(
            b"ELF",
            &[
                ("fuse.ko".into(), b"F".to_vec()),
                ("virtiofs.ko".into(), b"V".to_vec()),
            ],
        );
        assert!(a.starts_with(b"070701"));
        assert_eq!(a.len() % 4, 0);
        let text = String::from_utf8_lossy(&a);
        for name in [
            "dev/console",
            "init",
            "lib/modules/fuse.ko",
            "lib/modules/virtiofs.ko",
            "TRAILER!!!",
        ] {
            assert!(text.contains(&format!("{name}\0")), "{name}");
        }
        assert!(text.contains("fuse.ko\nvirtiofs.ko\n"));
        // The console is the character device 5:1.
        let at = text.find("dev/console").unwrap() - 110;
        assert_eq!(&text[at + 14..at + 22], "00002180");
        assert_eq!(&text[at + 78..at + 94], "0000000500000001");
    }

    #[test]
    fn only_an_elf_without_an_interpreter_is_static() {
        let mut elf = vec![0u8; 64 + 56];
        elf[..6].copy_from_slice(b"\x7fELF\x02\x01");
        elf[32] = 64;
        elf[54] = 56;
        elf[56] = 1;
        elf[64] = 1; // PT_LOAD
        assert!(static_elf(&elf));
        elf[64] = 3; // PT_INTERP
        assert!(!static_elf(&elf));
        elf[56] = 2; // a header past the end
        elf[64] = 1;
        assert!(!static_elf(&elf));
        assert!(!static_elf(b"#!/bin/sh\n"));
    }

    #[test]
    fn a_spec_needs_its_schema_and_absolute_programs() {
        let dir = tempfile::tempdir().unwrap();
        let write = |text: &str| {
            let p = dir.path().join("job.json");
            std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&p)
                .unwrap()
                .write_all(text.as_bytes())
                .unwrap();
            p
        };
        let ok = write(r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"]}"#);
        assert!(read_spec(&ok).is_ok());
        for bad in [
            r#"{"schema":"other","cwd":"/","argv":["/bin/true"]}"#,
            r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["true"]}"#,
            r#"{"schema":"eb-pipeline-guest-job-1","cwd":"rel","argv":["/bin/true"]}"#,
            r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"],"checks":[["x"]]}"#,
            r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"],"extra":1}"#,
            r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"],"env":{"A=B":"1"}}"#,
        ] {
            assert!(read_spec(&write(bad)).is_err(), "{bad}");
        }
    }
}

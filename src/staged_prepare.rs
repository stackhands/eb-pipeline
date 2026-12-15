//! `exec staged-prepare`: the preparation program eb-staged-rebuild runs
//! after a staged build and before the swap, with the path of the run's
//! `prepare-context.json`.
//!
//! With `--gid`, every staged package tree and every prepared module file
//! the context names gets that group and loses every permission of others,
//! as `exec licence-apply` does after a build in place. Without it nothing
//! changes. A non-zero status stops the swap and leaves the live tree as it
//! was.
//!
//! The walk holds a directory descriptor at each level and resolves every
//! name inside the directory it was listed in, without following a link: a
//! name that becomes a link after it was listed has neither its target's
//! group nor its target's mode changed. A link itself is left alone.

use serde_json::Value;
use std::ffi::{CStr, CString};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

fn check(r: libc::c_int) -> io::Result<()> {
    if r == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

pub(crate) fn open_at(dir: RawFd, name: &CStr, flags: libc::c_int) -> io::Result<OwnedFd> {
    // SAFETY: a NUL-terminated name relative to an open directory.
    let fd = unsafe {
        libc::openat(
            dir,
            name.as_ptr(),
            flags | libc::O_CLOEXEC | libc::O_NOFOLLOW,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: a descriptor this call owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(crate) fn fstat(fd: &OwnedFd) -> io::Result<libc::stat> {
    // SAFETY: zeroed is a valid stat; fstat fills it.
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: an open descriptor and a stat to fill.
    check(unsafe { libc::fstat(fd.as_raw_fd(), &mut st) })?;
    Ok(st)
}

pub(crate) fn kind(st: &libc::stat) -> libc::mode_t {
    st.st_mode & libc::S_IFMT
}

pub(crate) fn proc_fd(fd: &OwnedFd) -> PathBuf {
    PathBuf::from(format!("/proc/self/fd/{}", fd.as_raw_fd()))
}

/// Give NAME in DIR the group and take every permission from others, then
/// do the same below it when it is a directory; a link is left alone.
/// Counts what changed.
fn close_at(dir: RawFd, name: &CStr, gid: u32, count: &mut usize) -> io::Result<()> {
    let held = open_at(dir, name, libc::O_PATH)?;
    let st = fstat(&held)?;
    if kind(&st) == libc::S_IFLNK {
        return Ok(());
    }
    // A chown can clear the set-id bits, so the mode read before it is the
    // one written back, to the file held open.
    // SAFETY: a name in an open directory; -1 keeps the owner.
    check(unsafe { libc::fchownat(dir, name.as_ptr(), u32::MAX, gid, libc::AT_SYMLINK_NOFOLLOW) })?;
    let c = CString::new(proc_fd(&held).as_os_str().as_bytes())?;
    // SAFETY: the descriptor's own /proc path and a mode.
    check(unsafe { libc::chmod(c.as_ptr(), (st.st_mode & 0o7777 & !0o007) as libc::mode_t) })?;
    *count += 1;
    if kind(&st) != libc::S_IFDIR {
        return Ok(());
    }
    let d = open_at(dir, name, libc::O_RDONLY | libc::O_DIRECTORY)?;
    let again = fstat(&d)?;
    if (again.st_dev, again.st_ino) != (st.st_dev, st.st_ino) {
        return Err(io::Error::other(format!(
            "{} was replaced while it was being closed",
            name.to_string_lossy()
        )));
    }
    let mut names = Vec::new();
    for e in std::fs::read_dir(proc_fd(&d))? {
        names.push(CString::new(e?.file_name().as_bytes())?);
    }
    names.sort();
    for n in names {
        close_at(d.as_raw_fd(), &n, gid, count)?;
    }
    Ok(())
}

/// Close PATH and everything below it; a PATH that is a link or missing is
/// left alone.
fn close_path(path: &Path, gid: u32, count: &mut usize) -> io::Result<()> {
    let (Some(parent), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(io::Error::other(format!(
            "{} names no entry",
            path.display()
        )));
    };
    let p = CString::new(parent.as_os_str().as_bytes())?;
    // SAFETY: a NUL-terminated absolute path.
    let fd = unsafe {
        libc::open(
            p.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: a descriptor this call owns.
    let dir = unsafe { OwnedFd::from_raw_fd(fd) };
    let n = CString::new(name.as_bytes())?;
    match close_at(dir.as_raw_fd(), &n, gid, count) {
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => Ok(()),
        r => r,
    }
}

/// PATH with its links resolved, as far as it exists.
fn real(path: &Path) -> PathBuf {
    if let Ok(p) = std::fs::canonicalize(path) {
        return p;
    }
    match (path.parent(), path.file_name()) {
        (Some(d), Some(n)) => real(d).join(n),
        _ => path.to_path_buf(),
    }
}

/// The module paths of CONTEXT outside the trees it names: a staged tree
/// belongs under `stage_software`, a prepared module file under
/// `state_root`. A root the context does not name is not checked.
pub fn strays(context: &Value) -> Vec<String> {
    let mut found = Vec::new();
    let modules = context
        .get("modules")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for (key, root_key) in [("staged", "stage_software"), ("prepared", "state_root")] {
        let Some(root) = context
            .get(root_key)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let root = real(Path::new(root));
        for m in &modules {
            if let Some(p) = m.get(key).and_then(Value::as_str).filter(|s| !s.is_empty()) {
                if !real(Path::new(p)).starts_with(&root) {
                    found.push(p.to_string());
                }
            }
        }
    }
    found
}

/// Close every staged tree and prepared module file of CONTEXT to others,
/// in group GID; returns how many paths changed.
pub fn apply(context: &Value, gid: u32) -> io::Result<usize> {
    let mut count = 0;
    let modules = context
        .get("modules")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for m in &modules {
        for key in ["staged", "prepared"] {
            if let Some(p) = m.get(key).and_then(Value::as_str).filter(|s| !s.is_empty()) {
                let path = Path::new(p);
                if !path.is_absolute() {
                    return Err(io::Error::other(format!("{key} path {p} is not absolute")));
                }
                close_path(path, gid, &mut count)?;
            }
        }
    }
    Ok(count)
}

fn read_context(path: &Path) -> Result<Value, String> {
    let f =
        std::fs::File::open(path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
    let m = f
        .metadata()
        .map_err(|e| format!("cannot inspect {}: {e}", path.display()))?;
    // SAFETY: geteuid has no preconditions.
    if m.uid() != unsafe { libc::geteuid() } {
        return Err(format!("{} belongs to another account", path.display()));
    }
    serde_json::from_reader(io::BufReader::new(f))
        .map_err(|e| format!("{} is not JSON: {e}", path.display()))
}

/// `exec staged-prepare [--gid GID] CONTEXT`: 0 when done, 1 when refused.
pub fn main(gid: Option<u32>, context: &Path) -> i32 {
    let Some(gid) = gid else {
        println!("staged-prepare: no licence group; staged tree left as built");
        return 0;
    };
    let ctx = match read_context(context) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("staged-prepare: {e}");
            return 1;
        }
    };
    let outside = strays(&ctx);
    if !outside.is_empty() {
        eprintln!(
            "staged-prepare: outside the run's trees: {}",
            outside.join(", ")
        );
        return 1;
    }
    match apply(&ctx, gid) {
        Ok(n) => {
            println!("staged-prepare: group {gid}, no access for others, on {n} paths");
            0
        }
        Err(e) => {
            eprintln!("staged-prepare: {e}; the live tree was not swapped");
            1
        }
    }
}

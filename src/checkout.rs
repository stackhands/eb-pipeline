//! `exec update-checkout`: move a site checkout to its remote branch, then
//! give its files the permissions the stack expects of them.
//!
//! The checkout moves with `git fetch origin` and `git reset --keep
//! @{upstream}`. That needs no history in a shallow clone and still refuses
//! to overwrite a local change. A git failure stops the command with status 1
//! before any permission changes.
//!
//! The permission pass covers each top-level entry whose name does not start
//! with `.`:
//! - `--modes easyconfigs`: a directory named by one lowercase letter (the
//!   recipes) becomes readable by everyone, as `chmod -R go-rwx,go+rX` would
//!   do. Everything else is closed to group and others, as `chmod -R go-rwx`.
//! - `--modes easyblocks`: each entry gains read for group and others, as
//!   `chmod go+r`, without descending.
//!
//! The walk holds a descriptor for each directory and never follows a link.
//! A path it cannot change is reported and left as it was; such a path does
//! not stop the update.

use crate::staged_prepare::{fstat, kind, open_at, proc_fd};
use std::ffi::{CStr, CString};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Stdio};

/// Which permission pass follows the update.
#[derive(Clone, Copy, Debug, PartialEq, Eq, clap::ValueEnum)]
pub enum Modes {
    /// One-letter directories readable by all, the rest closed to group and others.
    Easyconfigs,
    /// Each top-level entry readable by group and others.
    Easyblocks,
}

/// `chmod go-rwx`.
pub fn closed(mode: u32) -> u32 {
    mode & !0o077
}

/// `chmod go-rwx,go+rX`: read for group and others, and search or execute
/// where the owner has it or the path is a directory.
pub fn readable(mode: u32, dir: bool) -> u32 {
    let x = if dir || mode & 0o100 != 0 { 0o011 } else { 0 };
    closed(mode) | 0o044 | x
}

/// `chmod go+r`.
pub fn shared(mode: u32) -> u32 {
    mode | 0o044
}

#[derive(Default)]
struct Tally {
    changed: usize,
    failed: usize,
}

fn chmod_held(held: &OwnedFd, mode: u32) -> io::Result<()> {
    let c = CString::new(proc_fd(held).as_os_str().as_bytes())?;
    // SAFETY: the descriptor's own /proc path and a mode.
    if unsafe { libc::chmod(c.as_ptr(), mode as libc::mode_t) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Set NAME in DIR to `new(mode, is_dir)`, and below it when `deep`.
fn walk(
    dir: RawFd,
    name: &CStr,
    shown: &Path,
    new: &dyn Fn(u32, bool) -> u32,
    deep: bool,
    t: &mut Tally,
) {
    if let Err(e) = walk_one(dir, name, shown, new, deep, t) {
        eprintln!("update-checkout: {}: {e}; left as it was", shown.display());
        t.failed += 1;
    }
}

fn walk_one(
    dir: RawFd,
    name: &CStr,
    shown: &Path,
    new: &dyn Fn(u32, bool) -> u32,
    deep: bool,
    t: &mut Tally,
) -> io::Result<()> {
    let held = open_at(dir, name, libc::O_PATH)?;
    let st = fstat(&held)?;
    if kind(&st) == libc::S_IFLNK {
        return Ok(());
    }
    let is_dir = kind(&st) == libc::S_IFDIR;
    let mode = st.st_mode & 0o7777;
    let want = new(mode, is_dir);
    if want != mode {
        chmod_held(&held, want)?;
        t.changed += 1;
    }
    if !deep || !is_dir {
        return Ok(());
    }
    let d = open_at(dir, name, libc::O_RDONLY | libc::O_DIRECTORY)?;
    let again = fstat(&d)?;
    if (again.st_dev, again.st_ino) != (st.st_dev, st.st_ino) {
        return Err(io::Error::other("replaced while it was being walked"));
    }
    let mut names = Vec::new();
    for e in std::fs::read_dir(proc_fd(&d))? {
        names.push(e?.file_name());
    }
    names.sort();
    for n in names {
        let c = CString::new(n.as_bytes())?;
        walk(d.as_raw_fd(), &c, &shown.join(&n), new, deep, t);
    }
    Ok(())
}

fn one_letter(name: &[u8]) -> bool {
    matches!(name, [c] if c.is_ascii_lowercase())
}

/// The permission pass over REPO; how many paths changed and how many could not.
fn pass(repo: &Path, modes: Modes) -> io::Result<(usize, usize)> {
    let p = CString::new(repo.as_os_str().as_bytes())?;
    // SAFETY: a NUL-terminated path.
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
    let root = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut names = Vec::new();
    for e in std::fs::read_dir(proc_fd(&root))? {
        let n = e?.file_name();
        if !n.as_bytes().starts_with(b".") {
            names.push(n);
        }
    }
    names.sort();
    let mut t = Tally::default();
    for n in names {
        let c = CString::new(n.as_bytes())?;
        let shown = repo.join(&n);
        match modes {
            Modes::Easyconfigs if one_letter(n.as_bytes()) => {
                walk(root.as_raw_fd(), &c, &shown, &readable, true, &mut t)
            }
            Modes::Easyconfigs => walk(
                root.as_raw_fd(),
                &c,
                &shown,
                &|m, _| closed(m),
                true,
                &mut t,
            ),
            Modes::Easyblocks => walk(
                root.as_raw_fd(),
                &c,
                &shown,
                &|m, _| shared(m),
                false,
                &mut t,
            ),
        }
    }
    Ok((t.changed, t.failed))
}

fn git(git: &Path, repo: &Path, args: &[&str]) -> Result<(), String> {
    let status = Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(args)
        .stdin(Stdio::null())
        .status()
        .map_err(|e| format!("cannot run {}: {e}", git.display()))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("git {}: {status}", args.join(" ")))
    }
}

/// `exec update-checkout`. Status 0 when the checkout is at its remote
/// branch (whatever paths the permission pass had to leave), 1 when git
/// failed or REPO cannot be listed, 2 when a path is not absolute or the
/// branch reads as an option.
pub fn main(git_bin: &Path, repo: &Path, branch: Option<&str>, modes: Modes) -> i32 {
    for p in [git_bin, repo] {
        if !p.is_absolute() {
            eprintln!("update-checkout: {}: not an absolute path", p.display());
            return 2;
        }
    }
    if branch.is_some_and(|b| b.is_empty() || b.starts_with('-')) {
        eprintln!("update-checkout: a branch name cannot be empty or start with `-`");
        return 2;
    }
    println!("update-checkout: {}", repo.display());
    let mut steps: Vec<Vec<&str>> = Vec::new();
    if let Some(b) = branch {
        steps.push(vec!["checkout", b, "--"]);
    }
    steps.push(vec!["fetch", "origin"]);
    steps.push(vec!["reset", "--keep", "@{upstream}"]);
    steps.push(vec!["--no-pager", "log", "--oneline", "-1"]);
    for s in &steps {
        if let Err(e) = git(git_bin, repo, s) {
            eprintln!("update-checkout: {}: {e}", repo.display());
            return 1;
        }
    }
    match pass(repo, modes) {
        Ok((changed, failed)) => {
            println!(
                "update-checkout: {}: {changed} modes changed, {failed} paths left as they were",
                repo.display()
            );
            0
        }
        Err(e) => {
            eprintln!("update-checkout: cannot list {}: {e}", repo.display());
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modes_match_symbolic_chmod_and_keep_the_special_bits() {
        assert_eq!(closed(0o2775), 0o2700);
        assert_eq!(closed(0o644), 0o600);
        assert_eq!(readable(0o2770, true), 0o2755);
        assert_eq!(readable(0o600, false), 0o644);
        assert_eq!(readable(0o710, false), 0o755);
        assert_eq!(readable(0o617, false), 0o644);
        assert_eq!(shared(0o600), 0o644);
        assert_eq!(shared(0o1700), 0o1744);
    }

    #[test]
    fn only_a_single_lowercase_letter_names_a_recipe_directory() {
        assert!(one_letter(b"a"));
        for n in [&b"A"[..], b"ab", b"1", b""] {
            assert!(!one_letter(n));
        }
    }
}

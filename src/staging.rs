//! Staged source downloads for the sources phase.
//!
//! EasyBuild writes a download into the final name of the file under the
//! first entry of its source path, and a file found there later is taken for
//! the source. A fetch killed while it downloads, as an aborted run's is,
//! leaves a part of the file under that name, and every later fetch fails its
//! checksum. So a fetch runs with a staging directory of its own ahead of the
//! source paths: what it downloads lands there, and only a fetch that exits
//! 0, after EasyBuild has verified the checksums, moves its files into the
//! first source path, by `rename` within one filesystem. What a fetch that
//! fails downloaded is removed, and a source path never holds a part of a
//! file.
//!
//! A run that is killed leaves its staging directory behind, where no later
//! fetch looks. Each staging directory `<name>` has a lock file
//! `<name>.lock` that its run holds, by a POSIX record lock, which a cluster
//! filesystem keeps for every node, for as long as it lives; a later run
//! removes the staging directories whose lock it can take, which no live run
//! holds.

use std::fs::File;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

/// Directory under the first source path that holds the staging directories.
pub const STAGING_DIR: &str = ".eb-pipeline-staging";

/// The staging directory of one run, removed when it is dropped.
pub struct Staging {
    root: PathBuf,
    dir: PathBuf,
    lock_path: PathBuf,
    _lock: File,
}

/// Take a POSIX write lock over the whole of `f` without waiting.
fn try_lock(f: &File) -> std::io::Result<()> {
    // SAFETY: a zeroed `libc::flock` is a valid value of that plain C struct,
    // and the descriptor is open for the whole call.
    let rc = unsafe {
        let mut l: libc::flock = std::mem::zeroed();
        l.l_type = libc::F_WRLCK as _;
        l.l_whence = libc::SEEK_SET as _;
        libc::fcntl(f.as_raw_fd(), libc::F_SETLK, &raw const l)
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

fn remove_dir(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_dir_all(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// Remove each staging directory of `parent` whose lock no live run holds.
/// This runs before the run takes a lock of its own there: a POSIX lock
/// belongs to the process, which a test of its own lock would release.
fn collect(parent: &Path, note: &mut impl FnMut(String)) {
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".lock"))
        else {
            continue;
        };
        if !entry.file_type().is_ok_and(|t| t.is_file()) {
            continue;
        }
        let Ok(f) = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)
        else {
            continue;
        };
        if try_lock(&f).is_err() {
            continue;
        }
        let dir = parent.join(name);
        match remove_dir(&dir) {
            Ok(()) => {
                let _ = std::fs::remove_file(&path);
                note(format!(
                    "removed {}: the staging directory of a run that ended without removing it",
                    dir.display()
                ));
            }
            Err(e) => note(format!("cannot remove {}: {e}", dir.display())),
        }
    }
}

impl Staging {
    /// Remove the staging directories of runs that are gone under `root`,
    /// the first source path, then make and lock this run's. `note` gets one
    /// line for each directory removed.
    pub fn open(root: &Path, mut note: impl FnMut(String)) -> Result<Staging, String> {
        let parent = root.join(STAGING_DIR);
        std::fs::create_dir_all(&parent)
            .map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
        collect(&parent, &mut note);
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let name = format!("{}-{nanos}", std::process::id());
        let lock_path = parent.join(format!("{name}.lock"));
        let lock = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&lock_path)
            .map_err(|e| format!("cannot create {}: {e}", lock_path.display()))?;
        try_lock(&lock).map_err(|e| format!("cannot lock {}: {e}", lock_path.display()))?;
        let dir = parent.join(&name);
        if let Err(e) = std::fs::create_dir(&dir) {
            let _ = std::fs::remove_file(&lock_path);
            return Err(format!("cannot create {}: {e}", dir.display()));
        }
        Ok(Staging {
            root: root.to_path_buf(),
            dir,
            lock_path,
            _lock: lock,
        })
    }

    /// The directory a fetch downloads into.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// `EASYBUILD_SOURCEPATH` of a fetch: the staging directory, then
    /// `paths`, the source paths, where the files already there are found.
    pub fn search_path(&self, paths: &[String]) -> String {
        std::iter::once(self.dir.display().to_string())
            .chain(paths.iter().cloned())
            .collect::<Vec<_>>()
            .join(":")
    }

    /// Move each regular file of the staging directory to the same place
    /// under the first source path, after a fetch that exited 0, and empty
    /// the staging directory. Returns how many files moved.
    pub fn promote(&self) -> Result<usize, String> {
        let mut moved = 0;
        let mut dirs = vec![self.dir.clone()];
        while let Some(d) = dirs.pop() {
            let entries =
                std::fs::read_dir(&d).map_err(|e| format!("cannot read {}: {e}", d.display()))?;
            for entry in entries {
                let entry = entry.map_err(|e| format!("cannot read {}: {e}", d.display()))?;
                let path = entry.path();
                let kind = entry
                    .file_type()
                    .map_err(|e| format!("cannot stat {}: {e}", path.display()))?;
                if kind.is_dir() {
                    dirs.push(path);
                    continue;
                }
                if !kind.is_file() {
                    continue;
                }
                let rel = path
                    .strip_prefix(&self.dir)
                    .expect("walked under the staging dir");
                let dest = self.root.join(rel);
                if let Some(p) = dest.parent() {
                    std::fs::create_dir_all(p)
                        .map_err(|e| format!("cannot create {}: {e}", p.display()))?;
                }
                std::fs::rename(&path, &dest).map_err(|e| {
                    format!("cannot move {} to {}: {e}", path.display(), dest.display())
                })?;
                moved += 1;
            }
        }
        self.clear()?;
        Ok(moved)
    }

    /// Empty the staging directory: what a fetch that failed downloaded is
    /// not used.
    pub fn clear(&self) -> Result<(), String> {
        remove_dir(&self.dir)
            .and_then(|()| std::fs::create_dir(&self.dir))
            .map_err(|e| format!("cannot empty {}: {e}", self.dir.display()))
    }
}

impl Drop for Staging {
    fn drop(&mut self) {
        let _ = remove_dir(&self.dir);
        let _ = std::fs::remove_file(&self.lock_path);
    }
}

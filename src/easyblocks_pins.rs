//! `--include-easyblocks-from-commit` pins, materialized by `run`.
//!
//! EasyBuild downloads and unpacks the whole easybuild-easyblocks
//! repository for such a pin. `run` instead keeps one blobless bare
//! repository per source URL under `[easyblocks_pins] cache`, fetches the
//! pinned commit and its first parent, and writes each easyblock file the
//! commit adds or changes under `files/<commit>/`, read-only and checked
//! against its digest when it is there already. The line then builds with
//! `--include-easyblocks=` those files, so no build needs the network for
//! them, and a routed build carries them like any other input.

use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::schema::EasyblocksPins;
use crate::util::ListLine;

/// The option a line pins its easyblocks with.
pub const PIN_OPTION: &str = "--include-easyblocks-from-commit";
const PREFIX: &str = "easybuild/easyblocks/";

/// The repository of one source URL in the cache.
pub struct Store {
    git: PathBuf,
    url: String,
    root: PathBuf,
    timeout: Duration,
}

fn full_sha(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Make `p` and every missing directory above it, refusing a component
/// that is a link or not a directory.
fn real_dirs(p: &Path) -> Result<(), String> {
    let mut cur = PathBuf::from("/");
    for c in p.components().skip(1) {
        cur.push(c);
        match std::fs::symlink_metadata(&cur) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => return Err(format!("{} is not a real directory", cur.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => match std::fs::create_dir(&cur) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(format!("cannot make {}: {e}", cur.display())),
            },
            Err(e) => return Err(format!("cannot read {}: {e}", cur.display())),
        }
    }
    Ok(())
}

impl Store {
    /// The store of `conf`'s URL.
    pub fn new(conf: &EasyblocksPins) -> Store {
        let key = crate::util::hex_lower(&Sha256::digest(conf.url.as_bytes()));
        Store {
            git: PathBuf::from(&conf.git),
            url: conf.url.clone(),
            root: Path::new(&conf.cache).join("repositories").join(key),
            timeout: Duration::from_secs(conf.timeout_seconds),
        }
    }

    fn git_dir(&self) -> PathBuf {
        self.root.join("objects.git")
    }

    /// Run git on the store's repository, without the host's git
    /// configuration, prompts or locale; its output, or why it failed.
    fn git(&self, args: &[&str], check: bool) -> Result<std::process::Output, String> {
        let mut c = Command::new(&self.git);
        c.arg("--git-dir")
            .arg(self.git_dir())
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("LC_ALL", "C");
        for v in [
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
            "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        ] {
            c.env_remove(v);
        }
        let shown = format!("git {}", args.join(" "));
        let mut child = c
            .spawn()
            .map_err(|e| format!("cannot run {}: {e}", self.git.display()))?;
        // Read the pipes on threads, so a large output cannot stall git.
        let mut out = child.stdout.take().expect("piped");
        let mut err = child.stderr.take().expect("piped");
        let o = std::thread::spawn(move || {
            let mut v = Vec::new();
            std::io::Read::read_to_end(&mut out, &mut v).map(|_| v)
        });
        let e = std::thread::spawn(move || {
            let mut v = Vec::new();
            std::io::Read::read_to_end(&mut err, &mut v).map(|_| v)
        });
        let deadline = Instant::now() + self.timeout;
        let status = loop {
            match child.try_wait() {
                Ok(Some(s)) => break s,
                Ok(None) if Instant::now() >= deadline => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!("{shown} took more than {:?}", self.timeout));
                }
                Ok(None) => std::thread::sleep(Duration::from_millis(50)),
                Err(e) => return Err(format!("{shown}: {e}")),
            }
        };
        let stdout = o.join().ok().and_then(Result::ok).unwrap_or_default();
        let stderr = e.join().ok().and_then(Result::ok).unwrap_or_default();
        if check && !status.success() {
            return Err(format!(
                "{shown} failed: {}",
                String::from_utf8_lossy(&stderr).trim()
            ));
        }
        Ok(std::process::Output {
            status,
            stdout,
            stderr,
        })
    }

    fn initialise(&self) -> Result<(), String> {
        let g = self.git_dir();
        match std::fs::symlink_metadata(&g) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => return Err(format!("{} is not a real bare repository", g.display())),
            Err(_) => {
                real_dirs(&self.root)?;
                let out = Command::new(&self.git)
                    .args(["init", "--quiet", "--bare"])
                    .arg(&g)
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", "/dev/null")
                    .stdin(Stdio::null())
                    .output()
                    .map_err(|e| format!("cannot run {}: {e}", self.git.display()))?;
                if !out.status.success() {
                    return Err(format!(
                        "git init --bare {} failed: {}",
                        g.display(),
                        String::from_utf8_lossy(&out.stderr).trim()
                    ));
                }
            }
        }
        let bare = self.git(&["rev-parse", "--is-bare-repository"], true)?;
        if bare.stdout.trim_ascii() != b"true" {
            return Err(format!("{} is not a bare repository", g.display()));
        }
        let origin = self.git(&["config", "--get", "remote.origin.url"], false)?;
        if !origin.status.success() {
            self.git(&["remote", "add", "origin", &self.url], true)?;
        } else if origin.stdout.trim_ascii() != self.url.as_bytes() {
            return Err(format!(
                "{} fetches from another URL than {}",
                g.display(),
                self.url
            ));
        }
        // A blobless repository reads a blob from its promisor remote.
        for (k, v) in [
            ("remote.origin.promisor", "true"),
            ("remote.origin.partialclonefilter", "blob:none"),
        ] {
            let cur = self.git(&["config", "--get", k], false)?;
            if !cur.status.success() || cur.stdout.trim_ascii() != v.as_bytes() {
                self.git(&["config", k, v], true)?;
            }
        }
        Ok(())
    }

    fn has_commit_and_parent(&self, pin: &str) -> Result<bool, String> {
        Ok(self
            .git(
                &["rev-parse", "--verify", "-q", &format!("{pin}^{{commit}}")],
                false,
            )?
            .status
            .success()
            && self
                .git(&["rev-parse", "--verify", "-q", &format!("{pin}^1")], false)?
                .status
                .success())
    }

    /// The files of `pin`'s first-parent diff under `easybuild/easyblocks/`
    /// that end in `.py` and that it adds or changes: each relative path,
    /// and the path of its checked copy in the cache.
    pub fn materialize(&self, pin: &str) -> Result<Vec<PathBuf>, String> {
        let pin = pin.to_ascii_lowercase();
        self.initialise()?;
        if !self.has_commit_and_parent(&pin)? {
            self.git(
                &[
                    "fetch",
                    "--quiet",
                    "--no-tags",
                    "--depth=2",
                    "--filter=blob:none",
                    "origin",
                    &pin,
                ],
                true,
            )?;
            if !self.has_commit_and_parent(&pin)? {
                return Err(format!(
                    "{pin} or its first parent is not in {} after a fetch",
                    self.url
                ));
            }
        }
        let parent = self.git(&["rev-parse", "--verify", &format!("{pin}^1")], true)?;
        let parent = String::from_utf8_lossy(parent.stdout.trim_ascii()).to_string();
        let diff = self.git(
            &[
                "diff-tree",
                "--no-commit-id",
                "--no-renames",
                "--name-status",
                "-r",
                "-z",
                &parent,
                &pin,
                "--",
                PREFIX,
            ],
            true,
        )?;
        let fields: Vec<&[u8]> = diff.stdout.split(|b| *b == 0).collect();
        let mut files = Vec::new();
        for pair in fields.chunks(2) {
            let [status, raw] = pair else { continue };
            if status.is_empty() || raw.is_empty() || !matches!(*status, b"A" | b"M") {
                continue;
            }
            let rel = std::str::from_utf8(raw)
                .map_err(|_| format!("{pin}: an easyblock path is not UTF-8"))?;
            if !rel.ends_with(".py") {
                continue;
            }
            let safe = rel.starts_with(PREFIX)
                && !rel.contains(',')
                && !rel.chars().any(|c| c.is_control() || c.is_whitespace())
                && rel
                    .split('/')
                    .all(|p| !p.is_empty() && p != "." && p != "..");
            if !safe {
                return Err(format!("{pin}: unsafe easyblock path {rel:?}"));
            }
            let entry = self.git(&["ls-tree", "-z", &pin, "--", rel], true)?;
            let meta = entry
                .stdout
                .split(|b| *b == b'\t')
                .next()
                .unwrap_or_default();
            let meta: Vec<&str> = std::str::from_utf8(meta)
                .unwrap_or_default()
                .split_whitespace()
                .collect();
            match meta.as_slice() {
                [mode, "blob", _] if *mode == "100644" || *mode == "100755" => {}
                [_, _, _] => return Err(format!("{pin}: {rel} is not a regular file")),
                _ => return Err(format!("{pin}: {rel} is not in the commit")),
            }
            let blob = self.git(&["cat-file", "blob", &format!("{pin}:{rel}")], true)?;
            let target = self.root.join("files").join(&pin).join(rel);
            publish(&target, &blob.stdout)?;
            files.push(target);
        }
        if files.is_empty() {
            return Err(format!("{pin} adds or changes no .py file under {PREFIX}"));
        }
        Ok(files)
    }
}

/// Write `content` read-only to `target`, unless a regular file with the
/// same digest is there; another file there is refused, never replaced.
fn publish(target: &Path, content: &[u8]) -> Result<(), String> {
    let digest = Sha256::digest(content);
    match std::fs::symlink_metadata(target) {
        Ok(m) if m.is_file() => {
            let have = std::fs::read(target)
                .map_err(|e| format!("cannot read {}: {e}", target.display()))?;
            if Sha256::digest(&have) == digest {
                return Ok(());
            }
            return Err(format!(
                "{} is in the cache with other content; refusing to replace it",
                target.display()
            ));
        }
        Ok(_) => return Err(format!("{} is not a regular file", target.display())),
        Err(_) => {}
    }
    let dir = target.parent().expect("a cache file has a directory");
    real_dirs(dir)?;
    let tmp = dir.join(format!(
        ".publish-{}-{}",
        std::process::id(),
        target.file_name().unwrap_or_default().to_string_lossy()
    ));
    let written = (|| {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o444)
            .open(&tmp)?;
        f.write_all(content)?;
        f.sync_all()?;
        std::fs::rename(&tmp, target)
    })();
    if let Err(e) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot write {}: {e}", target.display()));
    }
    Ok(())
}

/// The pins of `args`: `--include-easyblocks-from-commit=SHA` or the same
/// option followed by its value.
fn pins_of(args: &[String]) -> Result<Vec<(usize, usize, String)>, String> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        let (value, width) = if let Some(v) = a.strip_prefix(&format!("{PIN_OPTION}=")) {
            (v.to_string(), 1)
        } else if a == PIN_OPTION {
            let v = args
                .get(i + 1)
                .ok_or_else(|| format!("{PIN_OPTION} has no commit"))?;
            (v.clone(), 2)
        } else {
            i += 1;
            continue;
        };
        if !full_sha(&value) {
            return Err(format!(
                "{PIN_OPTION} needs a full 40-digit commit, not {value}"
            ));
        }
        out.push((i, width, value));
        i += width;
    }
    Ok(out)
}

/// `line` with each easyblocks pin replaced by the files `files` gives for
/// it, all `--include-easyblocks` values in one, where the first stood.
pub fn rewrite(
    line: &ListLine,
    files: &mut dyn FnMut(&str) -> Result<Vec<PathBuf>, String>,
) -> Result<Option<ListLine>, String> {
    let pins = pins_of(&line.args)?;
    if pins.is_empty() {
        return Ok(None);
    }
    let mut args: Vec<String> = Vec::new();
    let mut paths: Vec<String> = Vec::new();
    let mut first: Option<usize> = None;
    let mut i = 0;
    while i < line.args.len() {
        let a = &line.args[i];
        if let Some((_, width, pin)) = pins.iter().find(|(at, _, _)| *at == i) {
            first.get_or_insert(args.len());
            for f in files(pin)? {
                paths.push(f.display().to_string());
            }
            i += width;
            continue;
        }
        if let Some(v) = a.strip_prefix("--include-easyblocks=") {
            first.get_or_insert(args.len());
            paths.extend(v.split(',').map(str::to_string));
        } else if a == "--include-easyblocks" {
            first.get_or_insert(args.len());
            let v = line
                .args
                .get(i + 1)
                .ok_or("--include-easyblocks has no paths")?;
            paths.extend(v.split(',').map(str::to_string));
            i += 1;
        } else {
            args.push(a.clone());
        }
        i += 1;
    }
    args.insert(
        first.expect("a pin was found"),
        format!("--include-easyblocks={}", paths.join(",")),
    );
    let raw = std::iter::once(line.easyconfig.as_str())
        .chain(args.iter().map(String::as_str))
        .collect::<Vec<_>>()
        .join(" ");
    Ok(Some(ListLine {
        raw,
        easyconfig: line.easyconfig.clone(),
        args,
    }))
}

/// `lines` with every easyblocks pin materialized under `conf`'s cache,
/// under the cache's lock, and whether any line changed.
pub fn apply(conf: &EasyblocksPins, lines: Vec<ListLine>) -> Result<(Vec<ListLine>, bool), String> {
    if !lines
        .iter()
        .any(|l| l.args.iter().any(|a| a.starts_with(PIN_OPTION)))
    {
        return Ok((lines, false));
    }
    let store = Store::new(conf);
    real_dirs(&store.root)?;
    let lock_path = store.root.join("lock");
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(&lock_path)
        .map_err(|e| format!("cannot open {}: {e}", lock_path.display()))?;
    // SAFETY: `lock` is an open file for the whole call.
    if unsafe { libc::flock(std::os::fd::AsRawFd::as_raw_fd(&lock), libc::LOCK_EX) } != 0 {
        return Err(format!(
            "cannot lock {}: {}",
            lock_path.display(),
            std::io::Error::last_os_error()
        ));
    }
    let mut done: std::collections::BTreeMap<String, Vec<PathBuf>> = Default::default();
    let mut changed = false;
    let mut out = Vec::with_capacity(lines.len());
    for l in lines {
        let mut files = |pin: &str| -> Result<Vec<PathBuf>, String> {
            let key = pin.to_ascii_lowercase();
            if let Some(f) = done.get(&key) {
                return Ok(f.clone());
            }
            let f = store.materialize(&key)?;
            done.insert(key, f.clone());
            Ok(f)
        };
        match rewrite(&l, &mut files)? {
            Some(n) => {
                changed = true;
                out.push(n);
            }
            None => out.push(l),
        }
    }
    drop(lock);
    Ok((out, changed))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(raw: &str) -> ListLine {
        crate::util::parse_list(raw).unwrap().remove(0)
    }

    #[test]
    fn a_pin_becomes_the_files_in_one_include_easyblocks() {
        let sha = "a".repeat(40);
        let l = line(&format!(
            "X-1.eb --include-easyblocks=/k/a.py --include-systems=s {PIN_OPTION}={sha} --include-easyblocks /k/b.py"
        ));
        let mut files = |p: &str| {
            assert_eq!(p, sha);
            Ok(vec![PathBuf::from("/c/x.py"), PathBuf::from("/c/y.py")])
        };
        let n = rewrite(&l, &mut files).unwrap().unwrap();
        assert_eq!(
            n.args,
            [
                "--include-easyblocks=/k/a.py,/c/x.py,/c/y.py,/k/b.py",
                "--include-systems=s"
            ]
        );
        assert_eq!(
            n.raw,
            "X-1.eb --include-easyblocks=/k/a.py,/c/x.py,/c/y.py,/k/b.py --include-systems=s"
        );
        assert!(rewrite(&line("Y-1.eb -f"), &mut files).unwrap().is_none());
    }

    #[test]
    fn a_short_pin_is_refused() {
        let mut files = |_: &str| -> Result<Vec<PathBuf>, String> { panic!("no fetch") };
        let e = rewrite(&line(&format!("X-1.eb {PIN_OPTION}=abc")), &mut files).unwrap_err();
        assert!(e.contains("full 40-digit commit"), "{e}");
    }
}

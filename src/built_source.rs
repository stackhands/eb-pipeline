//! `check --built-sources`: a source tarball the recipe repository builds
//! from its own tracked files, rebuilt from `HEAD` and compared with the
//! committed tarball and with the SHA-256 each recipe declares for it.
//!
//! The archive is a property of the content only: the files `git archive
//! HEAD` gives for the tree (so nothing untracked in the working directory
//! reaches it), mode 644, or 755 for a file git records as executable,
//! directories 755, owner and group 0 with no names, one fixed modification
//! time, members sorted by name within each directory, in GNU tar format
//! padded to 10240-byte records: the bytes `tar --format=gnu --sort=name
//! --owner=0 --group=0 --numeric-owner --mtime=@T` writes under umask 022.

use crate::schema::BuiltSource;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};

const BLOCK: usize = 512;
const RECORD: usize = 10240;

/// One GNU tar header block.
pub fn header(
    name: &str,
    mode: u32,
    size: u64,
    mtime: u64,
    kind: u8,
) -> Result<[u8; BLOCK], String> {
    let mut h = [0u8; BLOCK];
    if name.len() > 99 {
        return Err(format!(
            "`{name}`: longer than 99 bytes, which needs a GNU long-name entry"
        ));
    }
    let mut put = |at: usize, s: &[u8]| h[at..at + s.len()].copy_from_slice(s);
    put(0, name.as_bytes());
    put(100, format!("{mode:07o}\0").as_bytes());
    put(108, b"0000000\0");
    put(116, b"0000000\0");
    put(124, format!("{size:011o}\0").as_bytes());
    put(136, format!("{mtime:011o}\0").as_bytes());
    put(148, b"        ");
    put(156, &[kind]);
    put(257, b"ustar  \0");
    let sum: u32 = h.iter().map(|b| u32::from(*b)).sum();
    h[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    Ok(h)
}

/// The tree as `git archive` gives it: each file's path below the tree,
/// whether it is executable, and its bytes; and the directories below it.
pub struct Tree {
    /// Path below the tree to (executable, bytes).
    pub files: BTreeMap<String, (bool, Vec<u8>)>,
    /// Directories below the tree.
    pub dirs: BTreeSet<String>,
}

/// The archive of `tree` under the top directory `top`.
pub fn archive(top: &str, mtime: u64, tree: &Tree) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    fn walk(
        out: &mut Vec<u8>,
        prefix: &str,
        rel: &str,
        mtime: u64,
        tree: &Tree,
    ) -> Result<(), String> {
        let mut children: BTreeSet<&str> = BTreeSet::new();
        let under = if rel.is_empty() {
            String::new()
        } else {
            format!("{rel}/")
        };
        for p in tree.files.keys().chain(tree.dirs.iter()) {
            if let Some(rest) = p.strip_prefix(&under) {
                if !rest.is_empty() {
                    children.insert(rest.split('/').next().unwrap_or(rest));
                }
            }
        }
        for c in children {
            let path = format!("{under}{c}");
            if let Some((exec, bytes)) = tree.files.get(&path) {
                let mode = if *exec { 0o755 } else { 0o644 };
                out.extend_from_slice(&header(
                    &format!("{prefix}{path}"),
                    mode,
                    bytes.len() as u64,
                    mtime,
                    b'0',
                )?);
                out.extend_from_slice(bytes);
                out.resize(out.len().div_ceil(BLOCK) * BLOCK, 0);
            } else {
                out.extend_from_slice(&header(&format!("{prefix}{path}/"), 0o755, 0, mtime, b'5')?);
                walk(out, prefix, &path, mtime, tree)?;
            }
        }
        Ok(())
    }
    out.extend_from_slice(&header(&format!("{top}/"), 0o755, 0, mtime, b'5')?);
    walk(&mut out, &format!("{top}/"), "", mtime, tree)?;
    out.resize(out.len() + 2 * BLOCK, 0);
    out.resize(out.len().div_ceil(RECORD) * RECORD, 0);
    Ok(out)
}

/// The tree `dir` of `repo`'s `HEAD`, read from `git archive`.
pub fn head_tree(git: &str, repo: &Path, dir: &str) -> Result<Tree, String> {
    let mut child = Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["archive", "--format=tar", "HEAD", "--", dir])
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot start {git}: {e}"))?;
    let mut bytes = Vec::new();
    child
        .stdout
        .take()
        .expect("piped")
        .read_to_end(&mut bytes)
        .map_err(|e| format!("cannot read git archive: {e}"))?;
    let out = child
        .wait_with_output()
        .map_err(|e| format!("git archive: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "git archive HEAD {dir} in {}: {}",
            repo.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let base = format!("{}/", dir.trim_end_matches('/'));
    let mut t = Tree {
        files: BTreeMap::new(),
        dirs: BTreeSet::new(),
    };
    let mut a = tar::Archive::new(&bytes[..]);
    for e in a
        .entries()
        .map_err(|e| format!("git archive output: {e}"))?
    {
        let mut e = e.map_err(|e| format!("git archive output: {e}"))?;
        let path = e
            .path()
            .map_err(|e| format!("git archive output: {e}"))?
            .to_string_lossy()
            .into_owned();
        let Some(rel) = path
            .strip_prefix(&base)
            .map(|r| r.trim_end_matches('/').to_string())
        else {
            continue;
        };
        if rel.is_empty() {
            continue;
        }
        match e.header().entry_type() {
            tar::EntryType::Directory => {
                t.dirs.insert(rel);
            }
            tar::EntryType::Regular => {
                let exec = e
                    .header()
                    .mode()
                    .map_err(|e| format!("git archive output: {e}"))?
                    & 0o111
                    != 0;
                let mut b = Vec::new();
                e.read_to_end(&mut b)
                    .map_err(|e| format!("git archive output: {e}"))?;
                t.files.insert(rel, (exec, b));
            }
            other => {
                return Err(format!(
                    "{path}: a {other:?} entry, which the archive cannot hold"
                ))
            }
        }
    }
    if t.files.is_empty() {
        return Err(format!(
            "{dir} is not in HEAD of {}, so there is nothing to archive",
            repo.display()
        ));
    }
    Ok(t)
}

/// The SHA-256 values the recipes in `dir` declare for the file `name`: in
/// each `.eb` file that names it, the first quoted 64-hex value on the line
/// of `'NAME':` or the line after it. Also the recipes that name it.
pub fn declared(dir: &Path, name: &str) -> Result<(Vec<String>, BTreeSet<String>), String> {
    let key = format!("'{name}':");
    let mut recipes = Vec::new();
    let mut found = BTreeSet::new();
    let mut entries: Vec<_> = std::fs::read_dir(dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "eb") && p.is_file())
        .collect();
    entries.sort();
    for p in entries {
        let text = std::fs::read_to_string(&p).map_err(|e| format!("{}: {e}", p.display()))?;
        if !text.contains(name) {
            continue;
        }
        recipes.push(
            p.file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
        );
        let lines: Vec<&str> = text.lines().collect();
        for (i, l) in lines.iter().enumerate() {
            if !l.contains(&key) {
                continue;
            }
            let after = &l[l.find(&key).unwrap_or(0) + key.len()..];
            let next = lines.get(i + 1).copied().unwrap_or("");
            if let Some(h) = first_hex(after).or_else(|| first_hex(next)) {
                found.insert(h);
            }
        }
    }
    Ok((recipes, found))
}

fn first_hex(s: &str) -> Option<String> {
    let b = s.as_bytes();
    (0..b.len()).find_map(|i| {
        let q = b[i];
        if q != b'\'' && q != b'"' {
            return None;
        }
        let w = b.get(i + 1..i + 65)?;
        (b.get(i + 65) == Some(&q)
            && w.iter()
                .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(c)))
        .then(|| String::from_utf8_lossy(w).into_owned())
    })
}

fn hex(b: &[u8]) -> String {
    Sha256::digest(b)
        .iter()
        .map(|x| format!("{x:02x}"))
        .collect()
}

/// What one built source came to.
#[derive(Debug, Default)]
pub struct Outcome {
    /// What `HEAD`'s content archives to.
    pub digest: String,
    /// Each disagreement.
    pub problems: Vec<String>,
    /// What was done or seen.
    pub notes: Vec<String>,
}

/// Rebuild `b` from `HEAD` of `repo`; compare it with the committed tarball
/// and the declared digests, or with `write`, replace the tarball.
pub fn run(b: &BuiltSource, repo: &Path, write: bool) -> Result<Outcome, String> {
    let tree = head_tree(&b.git, repo, &b.tree)?;
    let bytes = archive(&b.top, b.mtime, &tree)?;
    let mut o = Outcome {
        digest: hex(&bytes),
        ..Outcome::default()
    };
    let tarball = repo.join(&b.tarball);
    let name = tarball
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    let (recipes, declared) = declared(&repo.join(&b.recipes), &name)?;
    if recipes.is_empty() {
        o.problems.push(format!(
            "{}: no recipe in {} names {name}, so the check certifies a file nothing installs; remove the tarball and {} or restore the recipe's reference",
            b.tarball, b.recipes, b.tree
        ));
    } else if declared.is_empty() {
        o.notes.push(format!(
            "{} recipe(s) in {} name {name} and none declares a SHA-256 for it",
            recipes.len(),
            b.recipes
        ));
    }
    if write {
        crate::util::write_atomic(&tarball, &bytes)
            .map_err(|e| format!("{}: {e}", tarball.display()))?;
        o.notes.push(format!("wrote {} ({})", b.tarball, o.digest));
        for d in declared.iter().filter(|d| **d != o.digest) {
            o.notes.push(format!(
                "a recipe in {} still declares {d}; update it to {}",
                b.recipes, o.digest
            ));
        }
        return Ok(o);
    }
    let on_disk = std::fs::read(&tarball).map_err(|e| format!("{}: {e}", tarball.display()))?;
    let disk = hex(&on_disk);
    if disk != o.digest {
        o.problems.push(format!(
            "{} is {disk}, but HEAD's {} archives to {}: something untracked is inside it, or a tracked file changed without the tarball being rebuilt",
            b.tarball, b.tree, o.digest
        ));
    }
    for d in declared.iter().filter(|d| **d != o.digest) {
        o.problems.push(format!(
            "a recipe in {} declares {d} for {name}, which is not what HEAD's {} archives to ({})",
            b.recipes, b.tree, o.digest
        ));
    }
    Ok(o)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_directory_header_is_the_bytes_gnu_tar_writes() {
        // `tar --format=gnu --owner=0 --group=0 --numeric-owner
        // --mtime=@1577836800` gives this directory the checksum 007652.
        let h = header("hpc-utils/", 0o755, 0, 1_577_836_800, b'5').unwrap();
        assert_eq!(&h[148..156], b"007652\0 ");
        assert_eq!(&h[100..108], b"0000755\0");
        assert_eq!(&h[136..148], b"13602760400\0");
        assert_eq!(&h[257..265], b"ustar  \0");
        assert!(header(&"x".repeat(100), 0o644, 0, 0, b'0').is_err());
    }

    #[test]
    fn members_are_sorted_within_each_directory() {
        let f = |e: bool, s: &str| (e, s.as_bytes().to_vec());
        let tree = Tree {
            files: BTreeMap::from([
                ("b.py".to_string(), f(true, "print()\n")),
                ("a/z.md".to_string(), f(false, "z")),
                ("README.md".to_string(), f(false, "r")),
            ]),
            dirs: BTreeSet::from(["a".to_string()]),
        };
        let bytes = archive("top", 0, &tree).unwrap();
        assert_eq!(bytes.len() % RECORD, 0);
        let mut a = tar::Archive::new(&bytes[..]);
        let got: Vec<(String, u32)> = a
            .entries()
            .unwrap()
            .map(|e| {
                let e = e.unwrap();
                (
                    e.path().unwrap().to_string_lossy().into_owned(),
                    e.header().mode().unwrap(),
                )
            })
            .collect();
        assert_eq!(
            got,
            [
                ("top/".into(), 0o755),
                ("top/README.md".into(), 0o644),
                ("top/a/".into(), 0o755),
                ("top/a/z.md".into(), 0o644),
                ("top/b.py".into(), 0o755),
            ]
        );
    }

    #[test]
    fn declared_digests_are_read_beside_the_file_name() {
        let d = std::env::temp_dir().join(format!("ebp-built-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let h = "ab".repeat(32);
        crate::util::write_atomic(
            &d.join("X-1.eb"),
            format!("sources = ['t.tar']\nchecksums = [\n    {{'t.tar':\n     '{h}'}},\n]\n")
                .as_bytes(),
        )
        .unwrap();
        crate::util::write_atomic(&d.join("Y-1.eb"), b"name = 'Y'\n").unwrap();
        let (recipes, found) = declared(&d, "t.tar").unwrap();
        std::fs::remove_dir_all(&d).unwrap();
        assert_eq!(recipes, ["X-1.eb"]);
        assert_eq!(found, BTreeSet::from([h]));
    }
}

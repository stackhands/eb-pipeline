//! `exec update-checkout`: a checkout moves to its remote branch and its
//! files get the stack's permissions, without following a link.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

const GIT: &str = "/usr/bin/git";

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new(GIT)
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=A", "-c", "user.email=a@example.org"])
        .args([
            "-c",
            "commit.gpgsign=false",
            "-c",
            "init.defaultBranch=main",
        ])
        .args(args)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn mode(p: &Path) -> u32 {
    std::fs::symlink_metadata(p).unwrap().mode() & 0o7777
}

fn set(p: &Path, m: u32) {
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(m)).unwrap();
}

struct Repos {
    _d: tempfile::TempDir,
    root: PathBuf,
    clone: PathBuf,
    author: PathBuf,
}

/// An origin, a clone of it, and a second clone that pushes one more commit.
fn repos() -> Repos {
    let d = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(d.path()).unwrap();
    let origin = root.join("origin.git");
    std::fs::create_dir(&origin).unwrap();
    git(&origin, &["init", "-q", "--bare"]);
    let author = root.join("author");
    std::fs::create_dir(&author).unwrap();
    git(&author, &["init", "-q"]);
    std::fs::create_dir_all(author.join("a/abc")).unwrap();
    std::fs::write(author.join("a/abc/abc-1.eb"), "x").unwrap();
    std::fs::write(author.join("a/abc/run.sh"), "x").unwrap();
    set(&author.join("a/abc/run.sh"), 0o750);
    std::fs::create_dir_all(author.join("jenkins")).unwrap();
    std::fs::write(author.join("jenkins/site.toml"), "x").unwrap();
    git(&author, &["add", "."]);
    git(&author, &["commit", "-q", "-m", "one"]);
    git(
        &author,
        &["remote", "add", "origin", origin.to_str().unwrap()],
    );
    git(&author, &["push", "-q", "-u", "origin", "main"]);
    let clone = root.join("clone");
    git(
        &root,
        &[
            "clone",
            "-q",
            "--depth",
            "1",
            origin.to_str().unwrap(),
            "clone",
        ],
    );
    std::fs::write(author.join("a/abc/abc-2.eb"), "x").unwrap();
    git(&author, &["add", "."]);
    git(&author, &["commit", "-q", "-m", "two"]);
    git(&author, &["push", "-q"]);
    Repos {
        _d: d,
        root,
        clone,
        author,
    }
}

fn run(repo: &Path, modes: &str) -> (i32, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "exec",
            "update-checkout",
            "--git",
            GIT,
            "--branch",
            "main",
            "--modes",
            modes,
            "--repo",
        ])
        .arg(repo)
        .output()
        .unwrap();
    (
        out.status.code().unwrap(),
        format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        ),
    )
}

#[test]
fn a_shallow_clone_moves_to_its_remote_branch_and_recipes_open_while_the_rest_closes() {
    let r = repos();
    let outside = r.root.join("outside");
    std::fs::write(&outside, "x").unwrap();
    set(&outside, 0o600);
    std::os::unix::fs::symlink(&outside, r.clone.join("a/link")).unwrap();
    set(&r.clone.join("a/abc/abc-1.eb"), 0o600);
    set(&r.clone.join("jenkins/site.toml"), 0o664);
    set(&r.clone.join("jenkins"), 0o2775);
    let (rc, out) = run(&r.clone, "easyconfigs");
    assert_eq!(rc, 0, "{out}");
    assert_eq!(
        git(&r.clone, &["rev-parse", "HEAD"]),
        git(&r.author, &["rev-parse", "HEAD"])
    );
    assert!(r.clone.join("a/abc/abc-2.eb").exists());
    assert_eq!(mode(&r.clone.join("a/abc/abc-1.eb")), 0o644);
    assert_eq!(mode(&r.clone.join("a/abc/run.sh")) & 0o077, 0o055);
    assert_eq!(mode(&r.clone.join("a/abc")) & 0o077, 0o055);
    assert_eq!(mode(&r.clone.join("jenkins")), 0o2700);
    assert_eq!(mode(&r.clone.join("jenkins/site.toml")), 0o600);
    assert_eq!(mode(&outside), 0o600, "a link was followed");
    assert!(out.contains("paths left as they were"), "{out}");
}

#[test]
fn easyblocks_entries_gain_read_without_descending() {
    let r = repos();
    set(&r.clone.join("jenkins"), 0o700);
    set(&r.clone.join("jenkins/site.toml"), 0o600);
    let (rc, out) = run(&r.clone, "easyblocks");
    assert_eq!(rc, 0, "{out}");
    assert_eq!(mode(&r.clone.join("jenkins")), 0o744);
    assert_eq!(mode(&r.clone.join("jenkins/site.toml")), 0o600);
}

#[test]
fn a_local_change_the_update_would_overwrite_stops_it_before_any_mode_changes() {
    let r = repos();
    git(&r.author, &["rm", "-q", "a/abc/abc-1.eb"]);
    git(&r.author, &["commit", "-q", "-m", "three"]);
    git(&r.author, &["push", "-q"]);
    std::fs::write(r.clone.join("a/abc/abc-1.eb"), "local").unwrap();
    set(&r.clone.join("jenkins/site.toml"), 0o664);
    let (rc, out) = run(&r.clone, "easyconfigs");
    assert_eq!(rc, 1, "{out}");
    assert_eq!(
        std::fs::read_to_string(r.clone.join("a/abc/abc-1.eb")).unwrap(),
        "local"
    );
    assert_eq!(mode(&r.clone.join("jenkins/site.toml")), 0o664);
}

#[test]
fn relative_paths_and_option_like_branches_are_refused() {
    let r = repos();
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "exec",
            "update-checkout",
            "--git",
            "git",
            "--modes",
            "easyblocks",
            "--repo",
        ])
        .arg(&r.clone)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2));
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "exec",
            "update-checkout",
            "--git",
            GIT,
            "--modes",
            "easyblocks",
            "--branch=-x",
            "--repo",
        ])
        .arg(&r.clone)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2));
}

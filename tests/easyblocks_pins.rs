//! `[easyblocks_pins]` against a repository made here: the files a pinned
//! commit adds or changes, cached read-only, and a cache that differs.
//! git is the program at GIT, which these tests need.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;

use eb_pipeline::easyblocks_pins::{apply, PIN_OPTION};
use eb_pipeline::schema::EasyblocksPins;
use eb_pipeline::util::parse_list;

const GIT: &str = "/usr/bin/git";

fn git(dir: &Path, args: &[&str]) -> String {
    assert!(Path::new(GIT).is_file(), "these tests run git at {GIT}");
    let o = Command::new(GIT)
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_AUTHOR_NAME", "t")
        .env("GIT_AUTHOR_EMAIL", "t@example.org")
        .env("GIT_COMMITTER_NAME", "t")
        .env("GIT_COMMITTER_EMAIL", "t@example.org")
        .output()
        .unwrap();
    assert!(
        o.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&o.stderr)
    );
    String::from_utf8(o.stdout).unwrap().trim().to_string()
}

fn write(dir: &Path, rel: &str, text: &str) {
    let p = dir.join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

/// An upstream with a base commit and a pinned one that changes x.py, adds
/// y.py and a README, and removes z.py; the pinned commit's id.
fn upstream(dir: &Path) -> String {
    std::fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q", "-b", "main"]);
    git(dir, &["config", "uploadpack.allowAnySHA1InWant", "true"]);
    git(dir, &["config", "uploadpack.allowFilter", "true"]);
    write(dir, "easybuild/easyblocks/x/x.py", "old\n");
    write(dir, "easybuild/easyblocks/z/z.py", "gone\n");
    git(dir, &["add", "-A"]);
    git(dir, &["commit", "-q", "-m", "base"]);
    write(dir, "easybuild/easyblocks/x/x.py", "new\n");
    write(dir, "easybuild/easyblocks/y/y.py", "added\n");
    write(dir, "README", "not an easyblock\n");
    std::fs::remove_file(dir.join("easybuild/easyblocks/z/z.py")).unwrap();
    git(dir, &["add", "-A"]);
    git(dir, &["commit", "-q", "-m", "pinned"]);
    git(dir, &["rev-parse", "HEAD"])
}

#[test]
fn a_pinned_commit_builds_with_the_easyblocks_it_changes() {
    let d = tempfile::tempdir().unwrap();
    let up = d.path().join("upstream");
    let pin = upstream(&up);
    let conf = EasyblocksPins {
        cache: d.path().join("cache").display().to_string(),
        url: format!("file://{}", up.display()),
        git: GIT.into(),
        timeout_seconds: 60,
    };
    let lines = parse_list(&format!(
        "X-1.eb {PIN_OPTION}={pin} --include-easyblocks=/site/own.py\nY-1.eb\n"
    ))
    .unwrap();
    let (out, changed) = apply(&conf, lines.clone()).unwrap();
    assert!(changed);
    assert_eq!(out[1], lines[1]);
    let a = &out[0].args;
    assert_eq!(a.len(), 1, "{a:?}");
    let files: Vec<&str> = a[0]
        .strip_prefix("--include-easyblocks=")
        .unwrap()
        .split(',')
        .collect();
    assert_eq!(files.len(), 3, "{files:?}");
    assert!(
        files[0].ends_with(&format!("/files/{pin}/easybuild/easyblocks/x/x.py")),
        "{files:?}"
    );
    assert!(
        files[1].ends_with(&format!("/files/{pin}/easybuild/easyblocks/y/y.py")),
        "{files:?}"
    );
    assert_eq!(files[2], "/site/own.py");
    assert_eq!(std::fs::read_to_string(files[0]).unwrap(), "new\n");
    let mode = std::fs::metadata(files[0]).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o444);

    // A second run reads the cache again without a change.
    let (again, _) = apply(&conf, lines.clone()).unwrap();
    assert_eq!(again, out);

    // A cached file that differs from the commit is refused, not replaced.
    std::fs::set_permissions(files[0], std::fs::Permissions::from_mode(0o644)).unwrap();
    std::fs::write(files[0], "tampered\n").unwrap();
    let e = apply(&conf, lines).unwrap_err();
    assert!(e.contains("other content"), "{e}");

    // A commit the repository does not have stops the run.
    let gone = parse_list(&format!("X-1.eb {PIN_OPTION}={}\n", "0".repeat(40))).unwrap();
    assert!(apply(&conf, gone).is_err());
}

//! `eb-pipeline exec clear-locks`: an EasyBuild lock goes only when no build
//! job that may hold it is alive, asked of a stub squeue.
#![allow(clippy::disallowed_methods)]

#[path = "common/exec_stub.rs"]
mod exec_stub;

use exec_stub::write_exec;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const JOB: &str = "snel-nextProduction-build";

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// A scratch tree with a stub squeue that prints `jobs` and exits `code`,
/// recording its arguments in `calls`.
struct Tree {
    dir: tempfile::TempDir,
    squeue: PathBuf,
    calls: PathBuf,
}

impl Tree {
    fn new(jobs: &str, code: i32) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let squeue = dir.path().join("squeue");
        let calls = dir.path().join("calls");
        write_exec(
            &squeue,
            &format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\nprintf '{jobs}'\nexit {code}\n",
                calls.display()
            ),
        );
        Tree { dir, squeue, calls }
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.dir.path().join(rel)
    }

    fn clear(&self, sw: &Path, prefix: Option<&Path>) -> Output {
        let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
        c.args(["exec", "clear-locks", "--job-name", JOB])
            .arg("--squeue")
            .arg(&self.squeue)
            .env("EASYBUILD_INSTALLPATH_SOFTWARE", sw)
            .env_remove("SLURM_JOB_ID");
        if let Some(p) = prefix {
            c.arg("--site-prefix").arg(p);
        }
        c.output().unwrap()
    }

    fn calls(&self) -> String {
        std::fs::read_to_string(&self.calls).unwrap_or_default()
    }
}

/// The entries moved aside by hand or by an earlier run: never touched.
const ASIDE: [&str; 3] = [
    "PyTorch_2.10.lock.stale-30587971",
    "PyTorch_2.10.lock.retained-30587971",
    "PyTorch_2.10.lock.quarantined-1",
];

fn fill(locks: &Path) {
    std::fs::create_dir_all(locks.join("PyTorch_2.10.lock")).unwrap();
    for a in ASIDE {
        std::fs::create_dir_all(locks.join(a)).unwrap();
    }
}

fn assert_aside_kept(locks: &Path) {
    for a in ASIDE {
        assert!(locks.join(a).is_dir(), "{}/{a}", locks.display());
    }
}

#[test]
fn a_lock_whose_owner_is_gone_is_removed_and_set_aside_entries_stay() {
    let t = Tree::new("500:other-job\\n501:snel-nextProduction-shard\\n", 0);
    let sw = t.path("a/b/software");
    let locks = sw.join(".locks");
    fill(&locks);
    let outside = t.path("outside");
    std::fs::create_dir_all(outside.join("keep.lock")).unwrap();
    std::os::unix::fs::symlink(&outside, locks.join("link.lock")).unwrap();
    let o = t.clear(&sw, None);
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{err}");
    assert!(!locks.join("PyTorch_2.10.lock").exists(), "{err}");
    assert!(err.contains("removed"), "{err}");
    assert_aside_kept(&locks);
    assert!(std::fs::symlink_metadata(locks.join("link.lock")).is_err());
    assert!(outside.join("keep.lock").is_dir());
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    assert_eq!(
        t.calls(),
        format!("--all -h -u {uid} -t RUNNING,SUSPENDED,STOPPED,COMPLETING -o %i:%j\n")
    );
}

#[test]
fn a_live_build_job_keeps_every_lock_and_is_named() {
    let t = Tree::new(&format!("30587970:other\\n30587971:{JOB}\\n"), 0);
    let prefix = t.path("arch/H100/2026");
    let sw = prefix.join("software");
    let top = sw.join(".locks");
    let gpu = prefix
        .join("versions/2026.06/software/linux/x86_64/amd/zen4/accel/nvidia/cc90/software/.locks");
    fill(&top);
    fill(&gpu);
    let o = t.clear(&sw, Some(&prefix));
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{err}");
    for l in [&top, &gpu] {
        assert!(l.join("PyTorch_2.10.lock").is_dir(), "{err}");
        assert_aside_kept(l);
        let kept = format!(
            "kept {}: build job 30587971 ({JOB}) is alive and may hold it",
            l.join("PyTorch_2.10.lock").display()
        );
        assert!(err.contains(&kept), "{err}");
    }
    assert!(!err.contains("removed"), "{err}");
}

#[test]
fn the_job_this_step_runs_in_holds_no_lock() {
    let t = Tree::new(&format!("777:{JOB}\\n"), 0);
    let sw = t.path("a/b/software");
    let locks = sw.join(".locks");
    fill(&locks);
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "clear-locks", "--job-name", JOB])
        .arg("--squeue")
        .arg(&t.squeue)
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .env("SLURM_JOB_ID", "777")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert!(!locks.join("PyTorch_2.10.lock").exists());
}

#[test]
fn locks_stay_when_squeue_cannot_answer() {
    let t = Tree::new("", 1);
    let sw = t.path("a/b/software");
    let locks = sw.join(".locks");
    fill(&locks);
    let o = t.clear(&sw, None);
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{err}");
    assert!(locks.join("PyTorch_2.10.lock").is_dir());
    assert!(
        err.contains("cannot tell whether a build job holds the locks"),
        "{err}"
    );
}

#[test]
fn squeue_is_not_asked_without_a_lock() {
    let t = Tree::new("", 0);
    let sw = t.path("a/b/software");
    std::fs::create_dir_all(sw.join(".locks/x.lock.stale-1")).unwrap();
    let o = t.clear(&sw, None);
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert_eq!(t.calls(), "");
    let o = t.clear(&t.path("a/b/absent"), None);
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert_eq!(t.calls(), "");
}

#[test]
fn the_lock_entries_of_the_versioned_trees_go_down_to_depth_six() {
    let t = Tree::new("", 0);
    let prefix = t.path("arch/H100/2026");
    let sw = prefix.join("software");
    let linux = prefix.join("versions/2026.06/software/linux/x86_64/amd/zen4");
    let cpu = linux.join("software/.locks");
    // six levels below linux: x86_64/amd/zen4/accel/nvidia/cc90
    let gpu = linux.join("accel/nvidia/cc90/software/.locks");
    for l in [&cpu, &gpu] {
        fill(l);
    }
    // a lock inside an installed package is not the tree's and stays
    let inner = linux.join("software/Foo/1/.locks/x.lock");
    std::fs::create_dir_all(&inner).unwrap();
    let outside = t.path("outside");
    std::fs::create_dir_all(outside.join("software/.locks/y.lock")).unwrap();
    std::os::unix::fs::symlink(&outside, linux.join("accel/link")).unwrap();
    let o = t.clear(&sw, Some(&prefix));
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{err}");
    for l in [&cpu, &gpu] {
        assert!(
            !l.join("PyTorch_2.10.lock").exists(),
            "{}: {err}",
            l.display()
        );
        assert_aside_kept(l);
    }
    assert!(inner.is_dir());
    assert!(outside.join("software/.locks/y.lock").is_dir());
}

#[test]
fn shallow_paths_and_a_relative_squeue_are_refused() {
    let t = Tree::new("", 0);
    let sw = t.path("a/b/software");
    for bad in ["", "/a/b", "rel/a/b/c", "/a/../b/c"] {
        let o = t.clear(Path::new(bad), None);
        assert_eq!(o.status.code(), Some(78), "{bad}: {}", text(&o.stderr));
    }
    let o = t.clear(&sw, Some(Path::new("/a/b")));
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "exec",
            "clear-locks",
            "--job-name",
            JOB,
            "--squeue",
            "squeue",
        ])
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
    for args in [
        &["--job-name", JOB][..],
        &["--squeue", "/usr/bin/squeue"][..],
    ] {
        let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
            .args(["exec", "clear-locks"])
            .args(args)
            .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(2), "{}", text(&o.stderr));
    }
}

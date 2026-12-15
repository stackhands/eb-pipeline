//! `exec staged-prepare`, eb-staged-rebuild's preparation program.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

fn bin() -> Command {
    Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
}

fn mode(p: &Path) -> u32 {
    std::fs::symlink_metadata(p).unwrap().mode() & 0o7777
}

fn set(p: &Path, m: u32) {
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(m)).unwrap();
}

struct Run {
    _d: tempfile::TempDir,
    root: PathBuf,
    staged: PathBuf,
    prepared: PathBuf,
    outside: PathBuf,
    fifo: PathBuf,
    context: PathBuf,
}

/// A staged tree with a set-gid directory, a program, a document, a FIFO
/// and a link out of the tree, a prepared module file, and their context.
fn run(prepared_under_state: bool) -> Run {
    let d = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(d.path()).unwrap();
    let stage = root.join("gen/software");
    let staged = stage.join("Foo/1.0");
    std::fs::create_dir_all(staged.join("bin")).unwrap();
    std::fs::create_dir_all(staged.join("share")).unwrap();
    std::fs::write(staged.join("bin/foo"), "x").unwrap();
    std::fs::write(staged.join("share/doc"), "x").unwrap();
    set(&staged.join("bin/foo"), 0o755);
    set(&staged.join("share/doc"), 0o644);
    set(&staged, 0o2755);
    let fifo = staged.join("share/pipe");
    let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    // SAFETY: a valid path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o644) }, 0);
    let outside = root.join("outside");
    std::fs::write(&outside, "x").unwrap();
    set(&outside, 0o644);
    std::os::unix::fs::symlink(&outside, staged.join("share/link")).unwrap();
    let state = root.join("state");
    let prepared = if prepared_under_state {
        state.join("runs/r1/modules/Foo/1.0.lua")
    } else {
        root.join("elsewhere/1.0.lua")
    };
    std::fs::create_dir_all(prepared.parent().unwrap()).unwrap();
    std::fs::create_dir_all(state.join("runs/r1")).unwrap();
    std::fs::write(&prepared, "x").unwrap();
    set(&prepared, 0o644);
    let context = state.join("runs/r1/prepare-context.json");
    let ctx = serde_json::json!({
        "run_id": "r1",
        "stage_software": stage,
        "state_root": state,
        "modules": [{"rel": "Foo/1.0", "staged": staged, "prepared": prepared}],
    });
    std::fs::write(&context, ctx.to_string()).unwrap();
    Run {
        _d: d,
        root,
        staged,
        prepared,
        outside,
        fifo,
        context,
    }
}

fn gid() -> u32 {
    // SAFETY: getegid has no preconditions.
    unsafe { libc::getegid() }
}

#[test]
fn a_licensed_stage_closes_to_others_in_its_group() {
    let r = run(true);
    let o = bin()
        .args(["exec", "staged-prepare", "--gid", &gid().to_string()])
        .arg(&r.context)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let out = String::from_utf8_lossy(&o.stdout);
    // The tree, bin, share, bin/foo, share/doc, share/pipe and the module file.
    assert!(
        out.contains(&format!(
            "group {}, no access for others, on 7 paths",
            gid()
        )),
        "{out}"
    );
    assert_eq!(mode(&r.staged), 0o2750, "the set-gid bit stays");
    assert_eq!(mode(&r.staged.join("bin")), 0o750);
    assert_eq!(mode(&r.staged.join("bin/foo")), 0o750);
    assert_eq!(mode(&r.staged.join("share/doc")), 0o640);
    assert_eq!(mode(&r.fifo), 0o640);
    assert_eq!(mode(&r.prepared), 0o640);
    for p in [&r.staged, &r.staged.join("bin/foo"), &r.prepared] {
        assert_eq!(std::fs::metadata(p).unwrap().gid(), gid());
    }
    assert_eq!(
        mode(&r.outside),
        0o644,
        "a link's target outside the tree is not touched"
    );
    assert!(std::fs::symlink_metadata(r.staged.join("share/link"))
        .unwrap()
        .file_type()
        .is_symlink());
}

#[test]
fn without_a_group_nothing_changes() {
    let r = run(true);
    let o = bin()
        .args(["exec", "staged-prepare"])
        .arg(&r.context)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&o.stdout).contains("no licence group"));
    assert_eq!(mode(&r.staged.join("share/doc")), 0o644);
    assert_eq!(mode(&r.prepared), 0o644);
}

#[test]
fn a_path_outside_the_runs_trees_is_refused_before_anything_changes() {
    let r = run(false);
    let o = bin()
        .args(["exec", "staged-prepare", "--gid", &gid().to_string()])
        .arg(&r.context)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1));
    let err = String::from_utf8_lossy(&o.stderr);
    assert!(
        err.contains("outside the run's trees") && err.contains("elsewhere/1.0.lua"),
        "{err}"
    );
    assert_eq!(mode(&r.staged.join("share/doc")), 0o644);
    assert_eq!(mode(&r.prepared), 0o644);
    assert!(r.root.join("elsewhere").exists());
}

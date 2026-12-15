//! `eb-pipeline exec receipt` and `exec guest-home` from the command line.
#![allow(clippy::disallowed_methods)]

use std::process::Command;

fn ebp() -> Command {
    Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
}

#[test]
fn a_receipt_frozen_on_the_host_admits_only_the_sealed_phase() {
    let t = tempfile::tempdir().unwrap();
    let d = std::fs::canonicalize(t.path()).unwrap();
    let p = |s: &str| d.join(s).display().to_string();
    std::fs::write(d.join("list"), "x.eb\n").unwrap();
    std::fs::write(d.join("src"), "s\n").unwrap();
    let context = serde_json::json!({
        "argv": ["/bin/true", "a b"], "cluster": "c", "cpu_target": "t",
        "footprint_inodes": 5, "job_id": "7", "job_start": 9,
        "list_path": p("list"), "margin_inodes": 1, "prefix": "/sw", "source_paths": [p("src")],
    });
    std::fs::write(d.join("context.json"), context.to_string()).unwrap();
    let o = ebp()
        .args([
            "exec",
            "receipt",
            "freeze",
            &p("receipt.json"),
            &p("context.json"),
        ])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let digest = String::from_utf8(o.stdout).unwrap().trim().to_string();
    assert_eq!(digest.len(), 64);
    std::fs::write(d.join("cmdline"), format!("quiet kb.admission={digest}\n")).unwrap();
    let running = |argv: &[&str], job: &str| {
        let mut c = ebp();
        c.args(["exec", "receipt", "check-running"])
            .args([
                p("receipt.json"),
                p("cmdline"),
                p("context.json"),
                p("list"),
                "5".into(),
            ])
            .args(argv)
            .env_clear()
            .envs([
                ("SLURM_JOB_START_TIME", "9"),
                ("SLURM_CLUSTER_NAME", "c"),
                ("EESSI_SOFTWARE_SUBDIR_OVERRIDE", "t"),
                ("SLURM_JOB_ID", job),
                ("EESSI_SITE_SOFTWARE_PREFIX", "/sw"),
            ]);
        c.output().unwrap()
    };
    assert_eq!(running(&["/bin/true", "a b"], "7").status.code(), Some(0));
    let o = running(&["/bin/true", "a b"], "8");
    assert_eq!(o.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&o.stderr),
        "receipt: running-job_id\n"
    );
    let o = running(&["/bin/true", "--other"], "7");
    assert_eq!(
        String::from_utf8_lossy(&o.stderr),
        "receipt: running-argv\n"
    );
    let o = ebp()
        .args([
            "exec",
            "receipt",
            "verify",
            &p("receipt.json"),
            &p("cmdline"),
            &p("context.json"),
        ])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "the sealed /bin/true ran");
    let o = ebp().args(["exec", "receipt", "thaw"]).output().unwrap();
    assert_eq!(o.status.code(), Some(2));
    assert_eq!(String::from_utf8_lossy(&o.stderr), "receipt: usage\n");
}

#[test]
fn a_guest_home_that_does_not_hold_is_120() {
    let t = tempfile::tempdir().unwrap();
    let d = std::fs::canonicalize(t.path()).unwrap();
    std::fs::write(
        d.join("selected.json"),
        serde_json::json!({"guest_home": d.join("home"), "host_home": "/", "uid": 1, "job": "7",
                           "mode": "0700", "host_home_readonly_required": true})
        .to_string(),
    )
    .unwrap();
    let o = ebp()
        .args(["exec", "guest-home"])
        .arg(d.join("selected.json"))
        .arg(d.join("verified.json"))
        .env("SLURM_JOB_ID", "7")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(120));
    assert!(String::from_utf8_lossy(&o.stderr).starts_with("guest home: "));
    assert!(!d.join("verified.json").exists());
}

#![allow(clippy::disallowed_methods)]

mod common;

use eb_pipeline::{plan, resolve, schema::Site, site, util};
use std::path::PathBuf;
use std::process::Command;

fn bin() -> Command {
    Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
}

fn example(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("templates")
        .join(name)
}

const MINIMAL: &str = r#"
schema_version = 1
kind = "site"
[site]
name = "t"
[scheduler]
kind = "slurm"
launch = "/opt/slurm/bin/srun"
[phase_defaults]
build = "-p batch -c 4"
short = "-p batch -c 1"
[[targets]]
name = "cpu"
eb_optarch = "GCC:-march=a"
[targets.phases]
build = "-p big -c 64"
[targets.build_types.test]
eb_optarch = "GCC:-march=b"
[[targets]]
name = "other"
[filesystems]
scratch = "/scratch/x"
tmp = "/scratch/x/tmp"
build_path = "/scratch/x/build"
install_root = "/opt/eb"
log_root = "/opt/eb/logs"
[modules]
init = []
"#;

#[test]
fn examples_round_trip() {
    for f in ["workstation.toml", "small-cluster.toml", "eessi-site.toml"] {
        let text = std::fs::read_to_string(example(f)).unwrap();
        let a: Site = site::parse(&text).unwrap();
        let again = toml::to_string(&a).unwrap();
        let b: Site = site::parse(&again).unwrap();
        assert_eq!(a, b, "{f}");
        assert!(site::validate(&a, None).is_empty(), "{f}");
    }
}

#[test]
fn unknown_keys_are_rejected() {
    for (needle, repl) in [
        ("schema_version = 1", "schema_version = 1\nsurprise = 1"),
        ("[site]\nname = \"t\"", "[site]\nname = \"t\"\nsurprise = 1"),
        ("[modules]\ninit = []", "[modules]\ninit = []\nsurprise = 1"),
        ("name = \"other\"", "name = \"other\"\nsurprise = 1"),
    ] {
        let text = MINIMAL.replace(needle, repl);
        let err = site::parse(&text).unwrap_err();
        assert_eq!(err.code, 2);
        assert!(err.msg.contains("surprise"), "{}", err.msg);
    }
}

#[test]
fn missing_required_sections_are_rejected() {
    let cut = "[scheduler]\nkind = \"slurm\"\nlaunch = \"/opt/slurm/bin/srun\"\n";
    assert!(MINIMAL.contains(cut));
    assert!(site::parse(&MINIMAL.replace(cut, "")).is_err(), "{cut}");
}

#[test]
fn a_site_without_modules_loads_nothing() {
    let cut = "[modules]\ninit = []\n";
    assert!(MINIMAL.contains(cut));
    let s = site::parse(&MINIMAL.replace(cut, "")).expect("[modules] is optional");
    assert!(s.modules.init.is_empty());
    assert!(s.modules.lmod_cmd.is_none());
    assert!(site::validate(&s, None).is_empty());
}

#[test]
fn defaults_and_overrides_resolve() {
    let s = site::parse(MINIMAL).unwrap();
    assert!(site::validate(&s, None).is_empty());
    let v = resolve::explain(&s, None, Some("cpu"), Some("test")).unwrap();
    let t = &v["targets"][0];
    // target override wins over the default
    assert_eq!(t["phases"]["build"]["args"], "-p big -c 64");
    // default applies where the target is silent
    assert_eq!(t["phases"]["short"]["args"], "-p batch -c 1");
    // per build type override wins over the target value
    assert_eq!(t["eb_optarch"], "GCC:-march=b");
    let v = resolve::explain(&s, None, Some("cpu"), Some("production")).unwrap();
    assert_eq!(v["targets"][0]["eb_optarch"], "GCC:-march=a");
    // launch line: launch, job name, role arguments
    let launch: Vec<String> = serde_json::from_value(
        resolve::explain(&s, None, Some("other"), Some("production")).unwrap()["targets"][0]
            ["phases"]["build"]["launch"]
            .clone(),
    )
    .unwrap();
    assert_eq!(
        launch,
        [
            "/opt/slurm/bin/srun",
            "--job-name=t-production-build",
            "-p",
            "batch",
            "-c",
            "4"
        ]
    );
    assert!(resolve::explain(&s, None, Some("nope"), None).is_err());
}

#[test]
fn the_environment_names_the_site_file_and_the_site() {
    let s = site::parse(MINIMAL).unwrap();
    let env =
        |file| resolve::explain(&s, file, Some("cpu"), None).unwrap()["targets"][0]["env"].clone();
    let e = env(Some("/etc/eb/site.toml"));
    assert_eq!(e["EB_PIPELINE_SITE"], "/etc/eb/site.toml");
    assert_eq!(e["EB_PIPELINE_SITE_NAME"], "t");
    assert!(env(None).get("EB_PIPELINE_SITE").is_none());
    let v = plan_of(MINIMAL, "Foo-1.0.eb\n", "other");
    let e = &phase(&v, "build")["env"];
    assert!(
        e["EB_PIPELINE_SITE"]
            .as_str()
            .is_some_and(|f| f.starts_with('/') && f.ends_with("/site.toml")),
        "{e}"
    );
    assert_eq!(e["EB_PIPELINE_SITE_NAME"], "t");
}

#[test]
fn staged_targets_record_through_their_own_ledger_config() {
    // A ledger configuration records one `target`.
    let shared =
        format!("{MINIMAL}\n[rebuild]\nstaged = true\nledger_config = \"/etc/eb/ledger.json\"\n");
    let errs = site::validate(&site::parse(&shared).unwrap(), None);
    assert!(
        errs.iter().any(|e| e.starts_with("targets.other:")
            && e.contains("targets.cpu")
            && e.contains("/etc/eb/ledger.json")),
        "{errs:?}"
    );
    let own = shared.replace(
        "name = \"other\"",
        "name = \"other\"\nledger_config = \"/etc/eb/ledger-other.json\"",
    );
    let s = site::parse(&own).unwrap();
    assert!(site::validate(&s, None).is_empty());
    let v = resolve::explain(&s, None, None, None).unwrap();
    assert_eq!(v["targets"][0]["ledger_config"], "/etc/eb/ledger.json");
    assert_eq!(
        v["targets"][1]["ledger_config"],
        "/etc/eb/ledger-other.json"
    );
    // a target without staged rebuilds records nothing
    let unstaged = shared.replace("name = \"other\"", "name = \"other\"\nstaged = false");
    assert!(site::validate(&site::parse(&unstaged).unwrap(), None).is_empty());
}

#[test]
fn target_names_must_be_unique() {
    let text = MINIMAL.replace("name = \"other\"", "name = \"cpu\"");
    let s = site::parse(&text).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("duplicate")));
}

#[test]
fn licence_gate_fails_closed() {
    let text = format!(
        "{MINIMAL}\n[licences]\nenforce = true\n[licences.required]\nsoftware = [\"Foo\"]\n"
    );
    let s = site::parse(&text).unwrap();
    let errs = site::validate(&s, None);
    assert!(errs.iter().any(|e| e.starts_with("licences")), "{errs:?}");
}

#[test]
fn lists_dir_is_checked() {
    let d = tempfile::tempdir().unwrap();
    let text = MINIMAL.replace(
        "name = \"other\"",
        "name = \"other\"\nbuild_lists = [\"a.list\"]",
    );
    let s = site::parse(&text).unwrap();
    assert_eq!(site::validate(&s, Some(d.path())).len(), 1);
    std::fs::write(d.path().join("a.list"), "x\n").unwrap();
    assert!(site::validate(&s, Some(d.path())).is_empty());
}

#[test]
fn plan_is_deterministic_and_sorted() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(
        &list,
        "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb --rebuild\n",
    )
    .unwrap();
    let run = || {
        let o = bin()
            .args(["plan", "--site"])
            .arg(example("eessi-site.toml"))
            .arg("--list")
            .arg(&list)
            .args([
                "--target",
                "gpu-a",
                "--build-type",
                "production",
                "--run-id",
                "r1",
            ])
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(0));
        assert!(o.stderr.is_empty());
        o.stdout
    };
    let (a, b) = (run(), run());
    assert_eq!(a, b);
    let v: serde_json::Value = serde_json::from_slice(&a).unwrap();
    // serde_json maps are sorted; the raw bytes must already be in that order.
    let canonical = serde_json::to_string_pretty(&v).unwrap() + "\n";
    assert_eq!(canonical.as_bytes(), a);
    let names: Vec<&str> = v["phases"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "preflight",
            "licences",
            "shard",
            "sources",
            "admission",
            "build",
            "checks",
            "caches",
            "logs"
        ]
    );
    // the GPU target's build phase uses its own allocation
    let build = &v["phases"][5]["commands"][0]["argv"];
    assert!(build.to_string().contains("--gpus-per-node=4"));
}

#[test]
fn plan_refuses_empty_or_control_run_labels() {
    let dir = tempfile::tempdir().unwrap();
    let list = dir.path().join("build.list");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\n").unwrap();

    for (option, value) in [
        ("--build-type", ""),
        ("--build-type", "\n"),
        ("--run-id", ""),
        ("--run-id", "\r"),
    ] {
        let mut command = bin();
        command
            .args(["plan", "--site"])
            .arg(example("eessi-site.toml"))
            .arg("--list")
            .arg(&list)
            .args(["--target", "gpu-a"]);
        if option != "--build-type" {
            command.args(["--build-type", "production"]);
        }
        let output = command.arg(option).arg(value).output().unwrap();
        assert_eq!(
            output.status.code(),
            Some(2),
            "{option}={value:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(output.stdout.is_empty(), "{option}={value:?}");
    }
}

#[test]
fn run_refuses_empty_or_control_oom_nodes_before_input_loading() {
    for node in ["   ", "8:65536\n16:131072"] {
        let output = bin()
            .args([
                "run",
                "--site",
                "not-read.toml",
                "--list",
                "not-read.list",
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--oom-preflight",
                "--node",
                node,
            ])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("--node must be non-empty and contain no control characters"),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(output.stdout.is_empty());
    }
}

#[test]
fn plan_and_run_outputs_refuse_input_aliases_before_writing() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site.toml");
    let list = dir.path().join("build.list");
    let site_bytes = b"keep site bytes\n";
    let list_bytes = b"keep list bytes\n";
    std::fs::write(&site, site_bytes).unwrap();
    std::fs::write(&list, list_bytes).unwrap();
    let list_alias = dir.path().join("list-output.json");
    std::os::unix::fs::symlink(&list, &list_alias).unwrap();

    for (command, output_option, output, expected_input) in [
        ("plan", "--out", site.as_path(), "--site"),
        ("run", "--plan-out", list_alias.as_path(), "--list"),
        ("run", "--result", site.as_path(), "--site"),
        ("run", "--metrics-file", list.as_path(), "--list"),
    ] {
        let output = bin()
            .arg(command)
            .arg("--site")
            .arg(&site)
            .arg("--list")
            .arg(&list)
            .args(["--target", "cpu", "--build-type", "production"])
            .arg(output_option)
            .arg(output)
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(2),
            "{command} {output_option}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(output.stdout, b"");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(&format!(
                "{expected_input} and {output_option} must name different files"
            )),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(std::fs::read(&site).unwrap(), site_bytes);
        assert_eq!(std::fs::read(&list).unwrap(), list_bytes);
    }
}

#[test]
fn plan_succeeds_when_its_output_consumer_closes() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(example("eessi-site.toml"))
        .arg("--list")
        .arg(&list)
        .args([
            "--target",
            "gpu-a",
            "--build-type",
            "production",
            "--run-id",
            "r1",
        ])
        .stdout(common::closed_stdout())
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
}

#[test]
fn stdout_subcommands_succeed_when_consumer_closes() {
    let d = tempfile::tempdir().unwrap();
    let result = d.path().join("result.json");
    std::fs::write(
        &result,
        r#"{"kind":"result","site":"s","target":"t","build_type":"b","run_id":"r","sharded":false,"exit_code":0,"ended_at":"2026-11-17T20:00:00Z","duration_seconds":1.0}"#,
    )
    .unwrap();
    let site = d.path().join("site.toml");
    let site_text = std::fs::read_to_string(example("eessi-site.toml"))
        .unwrap()
        .replace(
            "/tmp/eessi-logs",
            &d.path().join("logs").display().to_string(),
        );
    std::fs::write(&site, site_text).unwrap();

    let cases: Vec<Vec<String>> = vec![
        vec!["schema".into()],
        vec!["init".into(), "--list".into()],
        vec!["init".into(), "--template".into(), "small-cluster".into()],
        vec![
            "targets".into(),
            "--site".into(),
            site.display().to_string(),
        ],
        vec![
            "targets".into(),
            "--site".into(),
            site.display().to_string(),
            "--format".into(),
            "json".into(),
        ],
        vec![
            "explain".into(),
            "--site".into(),
            site.display().to_string(),
            "--format".into(),
            "toml".into(),
        ],
        vec!["status".into(), "--site".into(), site.display().to_string()],
        vec![
            "metrics".into(),
            "--result".into(),
            result.display().to_string(),
        ],
        vec![
            "metrics".into(),
            "--result".into(),
            result.display().to_string(),
            "--format".into(),
            "json".into(),
        ],
    ];
    for args in &cases {
        let o = bin()
            .args(args)
            .stdout(common::closed_stdout())
            .output()
            .unwrap();
        assert_eq!(
            o.status.code(),
            Some(0),
            "args={args:?} stderr={}",
            String::from_utf8_lossy(&o.stderr)
        );
    }
}

#[test]
fn schema_subcommand_lists_every_key() {
    let o = bin().arg("schema").output().unwrap();
    assert_eq!(o.status.code(), Some(0));
    let text = String::from_utf8(o.stdout).unwrap();
    for (_, fields) in eb_pipeline::schema::SECTIONS {
        for f in *fields {
            assert!(text.contains(&format!("  {} (", f.key)), "{}", f.key);
        }
    }
}

#[test]
fn check_exit_codes() {
    let o = bin()
        .args(["check", "--site"])
        .arg(example("small-cluster.toml"))
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0));
    assert!(o.stdout.is_empty(), "stdout is reserved");
    let d = tempfile::tempdir().unwrap();
    let bad = d.path().join("bad.toml");
    std::fs::write(
        &bad,
        MINIMAL.replace("kind = \"site\"", "kind = \"target\""),
    )
    .unwrap();
    let o = bin().args(["check", "--site"]).arg(&bad).output().unwrap();
    assert_eq!(o.status.code(), Some(2));
    let o = bin().args(["check"]).output().unwrap();
    assert_eq!(o.status.code(), Some(2));
}

#[test]
fn explain_prints_toml_and_json() {
    for fmt in ["toml", "json"] {
        let o = bin()
            .args(["explain", "--site"])
            .arg(example("eessi-site.toml"))
            .args(["--target", "gpu-a", "--format", fmt])
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(0));
        let t = String::from_utf8(o.stdout).unwrap();
        assert!(t.contains("EESSI_ACCELERATOR_TARGET_OVERRIDE"), "{fmt}");
    }
}

#[test]
fn explain_refuses_empty_or_control_build_type() {
    for build_type in ["   ", "production\nother"] {
        let output = bin()
            .args(["explain", "--site"])
            .arg(example("eessi-site.toml"))
            .args(["--build-type", build_type])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("--build-type must be non-empty and contain no control characters"),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(output.stdout.is_empty());
    }
}

#[test]
fn plan_shows_job_id_placeholder_and_default_footprint() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(example("eessi-site.toml"))
        .arg("--list")
        .arg(&list)
        .args(["--target", "cpu-a", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0));
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let adm = v["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == "admission")
        .unwrap()["commands"][0]["argv"]
        .to_string();
    assert!(adm.contains("${SLURM_JOB_ID}"), "{adm}");
    assert!(adm.contains("150000"), "{adm}");
    assert!(v["log_dir"]
        .as_str()
        .unwrap()
        .ends_with("/<log-stamp>/cpu-a"));
}

#[test]
fn workstation_template_plans_no_scheduler_command() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(example("workstation.toml"))
        .arg("--list")
        .arg(&list)
        .args(["--target", "cpu", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let phases = v["phases"].as_array().unwrap();
    assert!(phases.iter().any(|p| p["name"] == "build"));
    for p in phases {
        for c in p["commands"].as_array().unwrap() {
            let argv = argv_of(c);
            assert!(
                !argv
                    .iter()
                    .any(|a| a.ends_with("srun") || a == "sbatch" || a == "salloc"),
                "{}: {argv:?}",
                p["name"]
            );
        }
    }
}

#[test]
fn check_warns_when_admission_has_no_live_jobs_user() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let without = text.replace("live_jobs_user = \"build-user\"\n", "");
    assert_ne!(without, text);
    for (site, warns) in [(without, true), (text, false)] {
        std::fs::write(&path, site).unwrap();
        let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
        let err = String::from_utf8(o.stderr).unwrap();
        assert_eq!(o.status.code(), Some(0), "{err}");
        assert_eq!(
            err.contains("admission.live_jobs_user is unset"),
            warns,
            "{err}"
        );
    }
}

#[test]
fn plan_expands_a_shard_plan() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\n").unwrap();
    let sp = d.path().join("shards");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("prelude.list"), "Zed-1.0-foss-2025a.eb\n").unwrap();
    std::fs::write(sp.join("shard-01.list"), "Foo-1.0-foss-2025a.eb\n").unwrap();
    std::fs::write(sp.join("shard-02.list"), "Bar-2.0-foss-2025a.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"prelude":{"file":"prelude.list","inode_footprint":7},
            "shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},
                      {"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}"#,
    )
    .unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(example("eessi-site.toml"))
        .arg("--list")
        .arg(&list)
        .args([
            "--target",
            "cpu-a",
            "--build-type",
            "production",
            "--shard-plan",
        ])
        .arg(&sp)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let phase = |n: &str| {
        v["phases"]
            .as_array()
            .unwrap()
            .iter()
            .find(|p| p["name"] == n)
            .unwrap()
            .clone()
    };
    let adm = phase("admission")["commands"].as_array().unwrap().clone();
    assert_eq!(adm.len(), 3);
    assert!(adm[0]["argv"].to_string().contains("\"7\""));
    assert!(adm[2]["argv"].to_string().contains("\"222\""));
    let builds: Vec<String> = phase("build")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["name"].as_str().unwrap().starts_with("build:"))
        .map(|c| c["name"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        builds,
        [
            "build:Zed-1.0-foss-2025a",
            "build:Foo-1.0-foss-2025a",
            "build:Bar-2.0-foss-2025a"
        ]
    );
}

#[test]
fn admission_needs_a_default_footprint() {
    let text = std::fs::read_to_string(example("eessi-site.toml"))
        .unwrap()
        .replace("default_footprint = 150000\n", "");
    let s = site::parse(&text).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("default_footprint")));
}

#[test]
fn rotate_needs_compress_after_days_and_a_later_delete() {
    // `eb-keep-logs rotate` refuses a call without --compress-after, and a
    // --delete-after that is not later.
    let site = |rotate: &str| format!("{MINIMAL}[logs]\n[logs.rotate]\n{rotate}");
    for missing in ["", "delete_after_days = 365\n"] {
        let err = site::parse(&site(missing)).unwrap_err();
        assert_eq!(err.code, 2);
        assert!(err.msg.contains("compress_after_days"), "{}", err.msg);
    }
    for delete in [30, 7] {
        let text = site(&format!(
            "compress_after_days = 30\ndelete_after_days = {delete}\n"
        ));
        let errs = site::validate(&site::parse(&text).unwrap(), None);
        assert!(
            errs.iter()
                .any(|e| e.starts_with("logs.rotate.delete_after_days:")),
            "{errs:?}"
        );
    }
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    for bad in [
        "delete_after_days = 365\n",
        "compress_after_days = 30\ndelete_after_days = 30\n",
    ] {
        std::fs::write(&path, site(bad)).unwrap();
        let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
        assert_eq!(o.status.code(), Some(2), "{bad}");
    }

    let ok = site("compress_after_days = 30\ndelete_after_days = 365\n");
    assert!(site::validate(&site::parse(&ok).unwrap(), None).is_empty());
    let v = plan_of(&ok, "Foo-1.0-foss-2025a.eb\n", "other");
    let a = argv_of(&phase(&v, "logs")["commands"][0]);
    let i = a.iter().position(|x| x == "eb-keep-logs").unwrap();
    assert_eq!(
        a[i + 1..],
        [
            "rotate",
            "/opt/eb/logs",
            "--compress-after",
            "30",
            "--delete-after",
            "365",
            "--lock-timeout",
            "0"
        ]
    );
    let only_compress = site("compress_after_days = 30\n");
    assert!(site::validate(&site::parse(&only_compress).unwrap(), None).is_empty());
}

/// Plan `list` for `target` of a site file given as text.
fn plan_of(site_text: &str, list: &str, target: &str) -> serde_json::Value {
    let d = tempfile::tempdir().unwrap();
    let s = d.path().join("site.toml");
    let l = d.path().join("l.txt");
    std::fs::write(&s, site_text).unwrap();
    std::fs::write(&l, list).unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args(["--target", target, "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    serde_json::from_slice(&o.stdout).unwrap()
}

#[cfg(unix)]
#[test]
fn plan_refuses_a_list_path_that_json_cannot_represent() {
    use std::os::unix::ffi::OsStringExt;

    let d = tempfile::tempdir().unwrap();
    let site = d.path().join("site.toml");
    let list = d
        .path()
        .join(std::ffi::OsString::from_vec(b"list-\xff.txt".to_vec()));
    std::fs::write(&site, MINIMAL).unwrap();
    std::fs::write(&list, "Foo-1.0.eb\n").unwrap();
    let output = bin()
        .args(["plan", "--site"])
        .arg(site)
        .arg("--list")
        .arg(list)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(2));
    assert_eq!(
        output.stderr,
        b"ERROR [main] -: --list path is not valid UTF-8 and cannot be represented in JSON\n"
    );
    assert_eq!(output.stdout, b"");
}

fn phase(v: &serde_json::Value, name: &str) -> serde_json::Value {
    v["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == name)
        .unwrap()
        .clone()
}

fn argv_of(c: &serde_json::Value) -> Vec<String> {
    c["argv"]
        .as_array()
        .unwrap()
        .iter()
        .map(|a| a.as_str().unwrap().to_string())
        .collect()
}

fn with_target(extra: &str) -> String {
    MINIMAL.replace("name = \"other\"", &format!("name = \"other\"\n{extra}"))
}

#[test]
fn zero_one_site_files_plan_as_before() {
    // none of the 0.2.0 keys set: no selection, no route extras, single install path
    let v = plan_of(MINIMAL, "Foo-1.0-foss-2025a.eb --rebuild\n", "other");
    assert!(v.get("deselected").is_none());
    let b = &phase(&v, "build")["env"];
    assert_eq!(b["EASYBUILD_INSTALLPATH"], "/opt/eb");
    assert!(b.get("EASYBUILD_INSTALLPATH_SOFTWARE").is_none());
    let c = &phase(&v, "build")["commands"][0];
    assert!(argv_of(c).contains(&"--rebuild".to_string()));
    assert!(c.get("env").is_none());
}

#[test]
fn keep_failed_runs_with_the_basic_output_style() {
    // Without a terminal, `eb --last-log` in EasyBuild's default style wraps
    // the path at 80 columns, and `eb-keep-logs failed` reads that path.
    for scheduler_env in ["", "[scheduler.env]\nEASYBUILD_OUTPUT_STYLE = \"rich\"\n"] {
        let site = format!("{MINIMAL}{scheduler_env}[logs]\nkeep_failed = true\n");
        let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\n", "other");
        let build = phase(&v, "build");
        let keep = &build["commands"][1];
        assert_eq!(keep["name"], "keep-failed:Foo-1.0-foss-2025a");
        assert_eq!(
            keep["env"]["EASYBUILD_OUTPUT_STYLE"], "basic",
            "{scheduler_env}"
        );
        assert!(build["commands"][0].get("env").is_none(), "{scheduler_env}");
    }
}

const SELECT_LIST: &str = "A-1.0.eb\nB-1.0.eb --only-targets=other\nC-1.0.eb --only-targets=x,other --rebuild\nD-1.0.eb --only-targets x\nE-1.0.eb --only-targets=x\n";

fn build_names(v: &serde_json::Value) -> Vec<String> {
    phase(v, "build")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["name"].as_str().unwrap().to_string())
        .filter(|n| n.starts_with("build:"))
        .collect()
}

#[test]
fn a_selector_option_without_a_value_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let site = dir.path().join("site.toml");
    let list = dir.path().join("build.list");
    std::fs::write(
        &site,
        MINIMAL.replace(
            "name = \"other\"",
            "name = \"other\"\n[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nwhen_absent = \"all\"\nstrip = true",
        ),
    )
    .unwrap();
    std::fs::write(&list, "Bad-1.0.eb --only-targets --rebuild\n").unwrap();

    let output = bin()
        .args(["plan", "--site"])
        .arg(&site)
        .arg("--list")
        .arg(&list)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, b"");
    assert_eq!(
        output.stderr,
        b"ERROR [main] -: selector option `--only-targets` needs a value in `Bad-1.0.eb --only-targets --rebuild`\n"
    );
}

#[test]
fn selection_in_plan() {
    let site = with_target(
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nwhen_absent = \"none\"\n",
    );
    let v = plan_of(&site, SELECT_LIST, "other");
    assert_eq!(build_names(&v), ["build:B-1.0", "build:C-1.0"]);
    let skipped: Vec<&str> = v["deselected"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["easyconfig"].as_str().unwrap())
        .collect();
    assert_eq!(skipped, ["A-1.0.eb", "D-1.0.eb", "E-1.0.eb"]);
    // the option stays on the line without strip
    let c = &phase(&v, "build")["commands"][0];
    assert!(argv_of(c).contains(&"--only-targets=other".to_string()));
}

#[test]
fn selection_when_absent_all_and_strip() {
    let site = with_target(
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nstrip = true\n",
    );
    let v = plan_of(&site, SELECT_LIST, "other");
    assert_eq!(
        build_names(&v),
        ["build:A-1.0", "build:B-1.0", "build:C-1.0"]
    );
    for c in phase(&v, "build")["commands"].as_array().unwrap() {
        assert!(!argv_of(c).iter().any(|a| a.contains("--only-targets")));
    }
    let c = &phase(&v, "build")["commands"][2];
    assert!(argv_of(c).contains(&"--rebuild".to_string()));
}

#[test]
fn selection_with_a_group_alias_and_an_exclude_option() {
    // `other` belongs to group `site`. A line that names the group is planned; a line that
    // excludes the target or its group is not, even when it also includes it.
    let site = with_target(
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\naliases = [\"site\"]\nexclude_option = \"--not-targets\"\nstrip = true\n",
    );
    let list = "A-1.0.eb\nB-1.0.eb --only-targets=site\nC-1.0.eb --only-targets=x\nD-1.0.eb --not-targets=other\nE-1.0.eb --only-targets=site --not-targets site\nF-1.0.eb --only-targets=other --not-targets=x --rebuild\n";
    let v = plan_of(&site, list, "other");
    assert_eq!(
        build_names(&v),
        ["build:A-1.0", "build:B-1.0", "build:F-1.0"]
    );
    for c in phase(&v, "build")["commands"].as_array().unwrap() {
        let argv = argv_of(c);
        assert!(!argv.iter().any(|a| a.contains("-targets")), "{argv:?}");
    }
    let last = &phase(&v, "build")["commands"][2];
    assert!(argv_of(last).contains(&"--rebuild".to_string()));
    assert_eq!(v["selected"], 3);
    assert_eq!(v["deselected"].as_array().unwrap().len(), 3);
}

#[test]
fn stripping_keeps_an_argument_the_list_reader_returns() {
    let text = with_target(
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nstrip = true\n",
    );
    let site = site::parse(&text).unwrap();
    let target = site.target("other").unwrap();
    let scope = resolve::Scope {
        site: &site,
        site_file: None,
        target,
        build_type: Some("production"),
        run_id: "r".into(),
        log_stamp: "20260101_000000".into(),
    };
    let planner = plan::Planner::new(scope, "list.txt".into());
    let lines = util::parse_list(
        "Foo-1.0.eb --only-targets=other --comment=\"it's\" --hooks=/tmp/a(b).py\n",
    )
    .unwrap();
    let (kept, _) = planner.select_lines(&lines).unwrap();
    let again = util::parse_list(&kept[0].raw).expect(&kept[0].raw);
    assert_eq!(again[0].easyconfig, "Foo-1.0.eb");
    assert_eq!(
        again[0].args,
        vec![
            "--comment=it's".to_string(),
            "--hooks=/tmp/a(b).py".to_string()
        ]
    );
    assert!(
        !kept[0].raw.contains("'--hooks"),
        "a parenthesis was shell-quoted: {}",
        kept[0].raw
    );
}

#[test]
fn selection_separator() {
    let site = with_target(
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nseparator = \"+\"\nwhen_absent = \"none\"\n",
    );
    let v = plan_of(
        &site,
        "A-1.0.eb --only-targets=x+other\nB-1.0.eb --only-targets=x,other\n",
        "other",
    );
    assert_eq!(build_names(&v), ["build:A-1.0"]);
}

#[test]
fn select_option_needs_its_leading_dashes() {
    for option in ["for", "-for"] {
        let frag = format!("[targets.select]\noption = \"{option}\"\nvalue = \"o\"\n");
        let s = site::parse(&with_target(&frag)).unwrap();
        let errs = site::validate(&s, None);
        assert!(
            errs.iter()
                .any(|e| e.contains("select.option") && e.contains("write `--for`")),
            "{option}: {errs:?}"
        );
    }
    let doc = eb_pipeline::schema::reference();
    let (_, select) = doc.split_once("[targets[].select]").unwrap();
    let (_, option) = select.split_once("option (string, required)").unwrap();
    let text = option.lines().nth(1).unwrap_or_default();
    assert!(text.contains("leading dashes"), "{text}");
}

#[test]
fn selection_is_validated() {
    for (frag, needle) in [
        ("option = \"only\"\nvalue = \"o\"", "select.option"),
        ("option = \"--x\"\nvalue = \"\"", "select.value"),
        (
            "option = \"--x\"\nvalue = \"o\"\nwhen_absent = \"some\"",
            "when_absent",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\nseparator = \"\"",
            "separator",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\naliases = [\"a,b\"]",
            "select.aliases",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\naliases = [\"o\"]",
            "repeats select.value",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\naliases = [\" gpu\"]",
            "surrounding whitespace",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\nexclude_option = \"not\"",
            "select.exclude_option",
        ),
        (
            "option = \"--x\"\nvalue = \"o\"\nexclude_option = \"--x\"",
            "must differ from select.option",
        ),
    ] {
        let s = site::parse(&with_target(&format!("[targets.select]\n{frag}\n"))).unwrap();
        let errs = site::validate(&s, None);
        assert!(errs.iter().any(|e| e.contains(needle)), "{frag}: {errs:?}");
    }
}

#[test]
fn plan_refuses_a_log_stamp_that_is_not_a_run_directory() {
    let d = tempfile::tempdir().unwrap();
    let s = d.path().join("site.toml");
    let l = d.path().join("l.txt");
    std::fs::write(&s, MINIMAL).unwrap();
    std::fs::write(&l, "Foo-1.0-foss-2025a.eb\n").unwrap();
    let plan = |stamp: &str, from_env: bool| {
        let mut c = bin();
        c.args(["plan", "--site"])
            .arg(&s)
            .arg("--list")
            .arg(&l)
            .args(["--target", "other", "--build-type", "production"]);
        if from_env {
            c.env("EB_PIPELINE_LOG_STAMP", stamp);
        } else {
            c.args(["--log-stamp", stamp]);
        }
        c.output().unwrap()
    };
    for from_env in [false, true] {
        for bad in [
            "2026-11-16",
            "20261116_0000",
            "../20261116_000000",
            "20261116_000000/x",
        ] {
            let o = plan(bad, from_env);
            assert_eq!(o.status.code(), Some(2), "{bad:?}");
            let err = String::from_utf8_lossy(&o.stderr);
            assert!(err.contains("--log-stamp"), "{bad:?}: {err}");
        }
        let o = plan("20261116_235959", from_env);
        assert_eq!(o.status.code(), Some(0));
        let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
        assert_eq!(v["log_dir"], "/opt/eb/logs/20261116_235959/other");
    }
}

#[test]
fn plan_rotates_with_utc_ages() {
    // Run directories are named in UTC; eb-keep-logs counts a run's age from
    // the local midnight of the date in its name.
    let site = format!("{MINIMAL}[logs]\n[logs.rotate]\ncompress_after_days = 30\n");
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\n", "other");
    let rotate = &phase(&v, "logs")["commands"][0];
    assert_eq!(rotate["name"], "rotate");
    assert_eq!(rotate["env"]["TZ"], "UTC");
}

#[test]
fn plan_rotates_without_waiting_for_another_rotate() {
    let site = format!("{MINIMAL}[logs]\n[logs.rotate]\ncompress_after_days = 30\n");
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\n", "other");
    let rotate = &phase(&v, "logs")["commands"][0];
    let a = argv_of(rotate);
    assert_eq!(a[a.len() - 2..], ["--lock-timeout", "0"]);
    assert_eq!(
        rotate["note"],
        "without --lock-timeout 0 when `eb-keep-logs --help` does not list it, as in eb-keep-logs 0.2.1"
    );
}

const ROUTE: &str = r#"[targets.route]
kind = "command"
command = "/opt/r/route --quiet"
args = ["--root", "{runtime_root}", "--ro", "{shares_ro}", "--rw", "{shares_rw}", "--tag", "{target}-{phase}"]
runtime_root = "/opt/rt"
shares_ro = ["{work_dir}", "/srv/x"]
shares_rw = ["{phase_dir}"]
receipt_digest_env = "DIGEST"
[targets.route.env]
MARK = "{phase_dir}"
"#;

fn cpu_shard_site(route: &str) -> String {
    format!(
        "{}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n[sources]\n",
        with_target(route)
    )
}

#[test]
fn cpu_prerequisites_without_cpu_args_launch_with_the_build_args() {
    // A target that names no CPU role: `stack shard --lift-cpu-prerequisites`
    // still lifts its CPU lines into a unit of their own, which must not
    // launch with no allocation at all and land on the default partition.
    let base = format!(
        "{}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n[sources]\n",
        MINIMAL
    );
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("cpu.list"), "Pre-1.0.eb\n").unwrap();
    std::fs::write(sp.join("s.list"), "Foo-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"cpu_prerequisites":{"file":"cpu.list"},"shards":[{"name":"shard-01","file":"s.list"}]}"#,
    )
    .unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "Pre-1.0.eb\nFoo-1.0.eb\n").unwrap();
    let launch = |site: &str| {
        let s = d.path().join("site.toml");
        std::fs::write(&s, site).unwrap();
        let o = bin()
            .args(["plan", "--site"])
            .arg(&s)
            .arg("--list")
            .arg(&l)
            .args([
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--shard-plan",
            ])
            .arg(&sp)
            .output()
            .unwrap();
        assert_eq!(
            o.status.code(),
            Some(0),
            "{}",
            String::from_utf8_lossy(&o.stderr)
        );
        let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
        let cmds = phase(&v, "build")["commands"].as_array().unwrap().clone();
        let argv = |name: &str| {
            let c = cmds.iter().find(|c| c["name"] == name).unwrap();
            let a = argv_of(c);
            a[..a.iter().position(|x| x == "bash" || x == "eb").unwrap()].join(" ")
        };
        (argv("build:Pre-1.0"), argv("build:Foo-1.0"))
    };
    let (pre, foo) = launch(&base);
    assert!(pre.contains("-p big -c 64"), "{pre}");
    assert_eq!(pre, foo);
    // a CPU role of its own still wins
    let (pre, _) = launch(&base.replace("[phase_defaults]", "[phase_defaults]\ncpu = \"-p c\""));
    assert!(pre.ends_with("-p c"), "{pre}");
}

#[test]
fn route_renders_args_env_and_separator() {
    let site =
        cpu_shard_site(ROUTE).replace("[phase_defaults]", "[phase_defaults]\ncpu = \"-p c\"");
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("cpu.list"), "Pre-1.0.eb\n").unwrap();
    std::fs::write(sp.join("s.list"), "Foo-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"cpu_prerequisites":{"file":"cpu.list"},"shards":[{"name":"shard-01","file":"s.list"}]}"#,
    )
    .unwrap();
    let s = d.path().join("site.toml");
    std::fs::write(&s, &site).unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "Pre-1.0.eb\nFoo-1.0.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args([
            "--target",
            "other",
            "--build-type",
            "production",
            "--shard-plan",
        ])
        .arg(&sp)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let cmds = phase(&v, "build")["commands"].as_array().unwrap().clone();
    let pre = cmds.iter().find(|c| c["name"] == "build:Pre-1.0").unwrap();
    let a = argv_of(pre);
    let log = v["log_dir"].as_str().unwrap();
    let sep = a.iter().position(|x| x == "--").unwrap();
    assert_eq!(
        a[..sep],
        [
            "/opt/r/route".to_string(),
            "--quiet".into(),
            "--root".into(),
            "/opt/rt".into(),
            "--ro".into(),
            "/scratch/x/build:/srv/x".into(),
            "--rw".into(),
            format!("{log}/build"),
            "--tag".into(),
            "other-build".into(),
        ]
    );
    // the phase command follows the separator
    assert_eq!(a[sep + 1], "/opt/slurm/bin/srun");
    assert!(a.contains(&"eb".to_string()));
    assert_eq!(pre["env"]["MARK"], format!("{log}/build"));
    assert_eq!(pre["env"]["EB_PIPELINE_ROUTE_RUNTIME_ROOT"], "/opt/rt");
    assert_eq!(
        pre["env"]["EB_PIPELINE_ROUTE_SHARES_RO"],
        "/scratch/x/build:/srv/x"
    );
    assert_eq!(pre["env"]["EB_PIPELINE_ROUTE_RECEIPT_DIGEST"], "${DIGEST}");
    // a non CPU-role command is not routed
    let foo = cmds.iter().find(|c| c["name"] == "build:Foo-1.0").unwrap();
    assert_eq!(argv_of(foo)[0], "/opt/slurm/bin/srun");
    assert!(foo.get("env").is_none());
}

#[test]
fn route_phases_select_what_is_routed() {
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("cpu.list"), "Pre-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"cpu_prerequisites":{"file":"cpu.list"},"shards":[]}"#,
    )
    .unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "Pre-1.0.eb\n").unwrap();
    let routed = |phases: &str| {
        let route = format!(
            "[targets.route]\nkind = \"command\"\ncommand = \"/opt/r/route\"\nargs = [\"{{phase}}\"]\n{phases}"
        );
        let s = d.path().join("site.toml");
        std::fs::write(&s, cpu_shard_site(&route)).unwrap();
        let o = bin()
            .args(["plan", "--site"])
            .arg(&s)
            .arg("--list")
            .arg(&l)
            .args([
                "--target",
                "other",
                "--build-type",
                "production",
                "--shard-plan",
            ])
            .arg(&sp)
            .output()
            .unwrap();
        assert_eq!(
            o.status.code(),
            Some(0),
            "{}",
            String::from_utf8_lossy(&o.stderr)
        );
        let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
        let first = |ph: &str| argv_of(&phase(&v, ph)["commands"][0])[0].clone();
        (first("sources"), first("build"))
    };
    // default: build only
    let (src, build) = routed("");
    assert_eq!(
        (src.as_str(), build.as_str()),
        ("/opt/slurm/bin/srun", "/opt/r/route")
    );
    let (src, build) = routed("phases = [\"build\", \"sources\"]\n");
    assert_eq!(
        (src.as_str(), build.as_str()),
        ("/opt/r/route", "/opt/r/route")
    );
    let (src, build) = routed("phases = [\"sources\"]\n");
    assert_eq!(
        (src.as_str(), build.as_str()),
        ("/opt/r/route", "/opt/slurm/bin/srun")
    );
}

#[test]
fn route_without_args_keeps_the_zero_one_argv() {
    let site = with_target("[targets.route]\nkind = \"command\"\ncommand = \"/opt/r/route\"\n");
    let s = site::parse(&site).unwrap();
    let launch = resolve::explain(&s, None, Some("other"), Some("production")).unwrap()["targets"]
        [0]["phases"]["cpu"]["launch"]
        .clone();
    assert_eq!(launch[0], "/opt/r/route");
    assert_eq!(launch[1], "/opt/slurm/bin/srun");
    assert!(!launch.to_string().contains("\"--\""));
}

#[test]
fn route_is_validated() {
    for (frag, needle) in [
        ("kind = \"none\"\nargs = [\"x\"]", "need kind command"),
        (
            "kind = \"command\"\ncommand = \"r\"\nargs = [\"{nope}\"]",
            "unknown placeholder",
        ),
        (
            "kind = \"command\"\ncommand = \"r\"\nshares_ro = [\"{runtime_root}\"]",
            "unknown placeholder",
        ),
        (
            "kind = \"command\"\ncommand = \"r\"\nphases = [\"caches\"]",
            "route.phases",
        ),
        (
            "kind = \"command\"\ncommand = \"r\"\nreceipt_digest_env = \"a-b\"",
            "receipt_digest_env",
        ),
    ] {
        let s = site::parse(&with_target(&format!("[targets.route]\n{frag}\n"))).unwrap();
        let errs = site::validate(&s, None);
        assert!(errs.iter().any(|e| e.contains(needle)), "{frag}: {errs:?}");
    }
}

#[test]
fn cpu_hardware_and_fetch_profile() {
    let site = format!(
        "{}\n[sources]\n",
        with_target(
            "[targets.hardware]\nvendor_id = \"v\"\ncpu_family = 1\nmodel = 2\n[targets.cpu_hardware]\nvendor_id = \"w\"\ncpu_family = 3\nmodel = 4\n[targets.fetch_profile]\nretries = 3\nmirror = \"m\"\n"
        )
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    let fetch = &phase(&v, "sources")["commands"][0]["env"];
    assert_eq!(
        fetch["EB_PIPELINE_FETCH_PROFILE"],
        "{\"mirror\":\"m\",\"retries\":3}"
    );
    // a non CPU-role command exports the base class
    assert_eq!(fetch["EB_PIPELINE_HW_VENDOR_ID"], "v");
    assert_eq!(fetch["EB_PIPELINE_HW_MODEL"], "2");
    let s = site::parse(&site).unwrap();
    let e = resolve::explain(&s, None, Some("other"), None).unwrap();
    assert_eq!(e["targets"][0]["cpu_hardware"]["model"], 4);
    // without cpu_hardware nothing is exported
    let site = with_target("[targets.hardware]\nvendor_id = \"v\"\n");
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    assert!(phase(&v, "build")["commands"][0].get("env").is_none());
}

#[test]
fn cpu_hardware_applies_to_cpu_role_units() {
    let site = with_target(
        "[targets.hardware]\nvendor_id = \"v\"\nmodel = 2\n[targets.cpu_hardware]\nvendor_id = \"w\"\nmodel = 4\n",
    ) + "\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n";
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("cpu.list"), "Pre-1.0.eb\n").unwrap();
    std::fs::write(sp.join("s.list"), "Foo-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"cpu_prerequisites":{"file":"cpu.list"},"shards":[{"name":"shard-01","file":"s.list"}]}"#,
    )
    .unwrap();
    let s = d.path().join("site.toml");
    std::fs::write(&s, &site).unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "Pre-1.0.eb\nFoo-1.0.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args([
            "--target",
            "other",
            "--build-type",
            "production",
            "--shard-plan",
        ])
        .arg(&sp)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let cmds = phase(&v, "build")["commands"].as_array().unwrap().clone();
    let env_of = |n: &str| cmds.iter().find(|c| c["name"] == n).unwrap()["env"].clone();
    assert_eq!(env_of("build:Pre-1.0")["EB_PIPELINE_HW_MODEL"], "4");
    assert_eq!(env_of("build:Foo-1.0")["EB_PIPELINE_HW_MODEL"], "2");
}

/// The hardware class reaches the source prefetch and build commands of the
/// lines, which build for one class of node, and no other command; the
/// schema text of `cpu_hardware` says so.
#[test]
fn only_prefetch_and_build_commands_carry_the_hardware_class() {
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("cpu.list"), "Pre-1.0.eb\n").unwrap();
    std::fs::write(sp.join("s.list"), "Foo-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{"cpu_prerequisites":{"file":"cpu.list","inode_footprint":5},"shards":[{"name":"shard-01","file":"s.list","inode_footprint":7}]}"#,
    )
    .unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "Pre-1.0.eb\nFoo-1.0.eb\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(example("eessi-site.toml"))
        .arg("--list")
        .arg(&l)
        .args(["--target", "gpu-a", "--build-type", "production"])
        .arg("--shard-plan")
        .arg(&sp)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let mut kinds = std::collections::BTreeSet::new();
    let mut models = std::collections::BTreeMap::new();
    for p in v["phases"].as_array().unwrap() {
        assert!(p["env"].get("EB_PIPELINE_HW_MODEL").is_none(), "{p}");
        for c in p["commands"].as_array().unwrap() {
            let name = c["name"].as_str().unwrap();
            kinds.insert(name.split(':').next().unwrap().to_string());
            if let Some(m) = c.get("env").and_then(|e| e.get("EB_PIPELINE_HW_MODEL")) {
                models.insert(name.to_string(), m.as_str().unwrap().to_string());
            }
        }
    }
    assert_eq!(
        kinds.into_iter().collect::<Vec<_>>(),
        [
            "admit",
            "build",
            "cache",
            "fetch",
            "keep-failed",
            "probe",
            "rotate"
        ]
    );
    let model = |n: &str| models.get(n).map(String::as_str);
    assert_eq!(model("fetch:Pre-1.0"), Some("17"));
    assert_eq!(model("build:Pre-1.0"), Some("17"));
    assert_eq!(model("fetch:Foo-1.0"), Some("1"));
    assert_eq!(model("build:Foo-1.0"), Some("1"));
    assert_eq!(models.len(), 4, "{models:?}");
    let doc = eb_pipeline::schema::Target::FIELDS
        .iter()
        .find(|f| f.key == "cpu_hardware")
        .unwrap()
        .doc;
    assert!(
        doc.contains("source prefetch and build commands") && !doc.contains("every command"),
        "{doc}"
    );
}

#[test]
fn target_package_env_wins_per_key() {
    let site = with_target("[targets.package_env.Foo]\nB = \"target\"\nC = \"target\"\n").replace(
        "[modules]\ninit = []",
        "[modules]\ninit = []\n[modules.package_env.Foo]\nA = \"global\"\nB = \"global\"\n",
    );
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\nBar-1.0.eb\n", "other");
    let cmds = phase(&v, "build")["commands"].as_array().unwrap().clone();
    let e = &cmds[0]["env"];
    assert_eq!(e["A"], "global");
    assert_eq!(e["B"], "target");
    assert_eq!(e["C"], "target");
    assert!(cmds[1].get("env").is_none());
    // another target keeps the global value only
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\n", "cpu");
    let e = &phase(&v, "build")["commands"][0]["env"];
    assert_eq!(e["B"], "global");
    assert!(e.get("C").is_none());
}

#[test]
fn install_path_variables() {
    let v = plan_of(MINIMAL, "Foo-1.0.eb\n", "other");
    let e = &phase(&v, "build")["env"];
    assert_eq!(e["EASYBUILD_INSTALLPATH"], "/opt/eb");
    assert!(e.get("EASYBUILD_READ_ONLY_INSTALLDIR").is_none());

    let site = MINIMAL.replace(
        "install_root = \"/opt/eb\"",
        "install_root = \"/opt/eb\"\nexport_install_vars = \"split\"\nread_only_installdir = true\nread_only_installdir_value = \"True\"",
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    let e = &phase(&v, "build")["env"];
    assert!(e.get("EASYBUILD_INSTALLPATH").is_none());
    assert_eq!(e["EASYBUILD_INSTALLPATH_SOFTWARE"], "/opt/eb/software");
    assert_eq!(e["EASYBUILD_INSTALLPATH_MODULES"], "/opt/eb/modules");
    assert_eq!(e["EASYBUILD_READ_ONLY_INSTALLDIR"], "True");

    // the target's roots win in split mode
    let site = site.replace(
        "name = \"other\"",
        "name = \"other\"\nsoftware_root = \"/srv/sw\"\nmodules_root = \"/srv/mod\"",
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    let e = &phase(&v, "build")["env"];
    assert_eq!(e["EASYBUILD_INSTALLPATH_SOFTWARE"], "/srv/sw");
    assert_eq!(e["EASYBUILD_INSTALLPATH_MODULES"], "/srv/mod");

    // the default value of the read-only variable is 1
    let site = MINIMAL.replace(
        "install_root = \"/opt/eb\"",
        "install_root = \"/opt/eb\"\nread_only_installdir = true",
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    assert_eq!(
        phase(&v, "build")["env"]["EASYBUILD_READ_ONLY_INSTALLDIR"],
        "1"
    );

    let bad = MINIMAL.replace(
        "install_root = \"/opt/eb\"",
        "install_root = \"/opt/eb\"\nexport_install_vars = \"both\"",
    );
    let s = site::parse(&bad).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("export_install_vars")));
}

#[test]
fn cache_init_module_default_and_override() {
    let site = format!(
        "{MINIMAL}\n[caches]\ncommand = \"/opt/w\"\ninit_module = \"dflt\"\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\n[[caches.targets]]\ntarget = \"other\"\nconfig = \"/opt/c2\"\ninit_module = \"mine\"\n"
    );
    let cache_module = |t: &str| {
        let v = plan_of(&site, "Foo-1.0.eb\n", t);
        phase(&v, "caches")["commands"][0]["env"]["EB_PIPELINE_CACHE_INIT_MODULE"].clone()
    };
    assert_eq!(cache_module("cpu"), "dflt");
    assert_eq!(cache_module("other"), "mine");
    // no default and no entry value: nothing exported
    let site = site.replace("init_module = \"dflt\"\n", "");
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    assert!(phase(&v, "caches")["commands"][0]["env"]
        .get("EB_PIPELINE_CACHE_INIT_MODULE")
        .is_none());
}

#[test]
fn cache_finalize_runs_the_argv_through_the_exec_step() {
    let site = format!(
        "{MINIMAL}\n[caches]\nfinalize = [\"${{EBROOTPYTHON}}/bin/python3\", \"-I\", \"f.py\"]\nbindings = \"/opt/b.json\"\nbindings_sha256 = \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\ninit_module = \"2026\"\nmodules = [\"Py/3\", \"X/1\"]\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\nconfig_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\nkeep_env = [\"PREFIX\", \"OTHER\"]\n"
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let c = &phase(&v, "caches")["commands"][0];
    let a = argv_of(c);
    let i = a.iter().position(|x| x == "cache-finalize").unwrap();
    assert_eq!(a[i - 1], "exec");
    assert_eq!(
        a[i + 1..],
        ["--", "${EBROOTPYTHON}/bin/python3", "-I", "f.py"]
    );
    let env = &c["env"];
    assert_eq!(
        env["EB_PIPELINE_CACHE_CONFIG_SHA256"],
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    );
    assert_eq!(
        env["EB_PIPELINE_CACHE_BINDINGS_SHA256"],
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    );
    assert_eq!(env["EB_PIPELINE_CACHE_MODULES"], "Py/3 X/1");
    assert_eq!(env["EB_PIPELINE_CACHE_KEEP_ENV"], "PREFIX OTHER");
    assert_eq!(env["EB_PIPELINE_CACHE_INIT_MODULE"], "2026");
}

#[test]
fn cache_finalize_needs_its_pins_and_an_explicit_program() {
    let good = format!(
        "{MINIMAL}\n[caches]\nfinalize = [\"/usr/bin/python3\"]\nbindings = \"/opt/b\"\nbindings_sha256 = \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\ninit_module = \"m\"\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\nconfig_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n"
    );
    let errs = |text: &str| site::validate(&site::parse(text).unwrap(), None);
    assert!(errs(&good).is_empty(), "{:?}", errs(&good));
    let cases = [
        (good.replace("config_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n", ""), "config_sha256 is required"),
        (good.replace("config_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"", "config_sha256 = \"AB\""), "config_sha256 is not 64"),
        (good.replace("bindings_sha256 = \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\n", ""), "bindings_sha256: required"),
        (good.replace("/usr/bin/python3", "python3"), "not an absolute path"),
        (good.replace("init_module = \"m\"\n", ""), "no init_module"),
        (good.replace("[caches]\n", "[caches]\ncommand = \"/opt/w\"\n"), "not both"),
        (good.replace("config_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n", "config_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\nkeep_env = [\"A-B\"]\n"), "not a variable name"),
    ];
    for (text, want) in cases {
        let e = errs(&text);
        assert!(e.iter().any(|m| m.contains(want)), "{want}: {e:?}");
    }
}

fn fetch_argvs(v: &serde_json::Value) -> Vec<Vec<String>> {
    phase(v, "sources")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| {
            let a = argv_of(c);
            let i = a.iter().position(|x| x == "eb").unwrap();
            a[i..].to_vec()
        })
        .collect()
}

const ROBOT_LIST: &str = "A-1.eb --robot --rebuild\nB-1.eb --robot=/opt/ec\nC-1.eb --robot=/opt/ec --robot-paths=/opt/x:\nD-1.eb -r\n";

#[test]
fn sources_alloc_replaces_the_short_role_of_the_prefetch() {
    // A fetch of a large bundle downloads for longer than the short role's
    // time limit, and a site may have a partition meant for downloads.
    let launch = |site: &str| -> Vec<String> {
        let v = plan_of(site, "Foo-1.0.eb\n", "other");
        let a = argv_of(&phase(&v, "sources")["commands"][0]);
        let i = a.iter().position(|x| x == "eb").unwrap();
        a[..i].to_vec()
    };
    let short = launch(&format!("{MINIMAL}\n[sources]\n"));
    assert!(short.windows(2).any(|w| w == ["-p", "batch"]), "{short:?}");
    let staged = launch(&format!(
        "{MINIMAL}\n[sources]\nalloc = \"-p staging -t 2:00:00\"\n"
    ));
    assert!(
        staged.windows(2).any(|w| w == ["-p", "staging"]),
        "{staged:?}"
    );
    assert!(
        staged.windows(2).any(|w| w == ["-t", "2:00:00"]),
        "{staged:?}"
    );
    assert!(!staged.iter().any(|x| x == "batch"), "{staged:?}");
}

#[test]
fn prefetch_keeps_the_robot_by_default() {
    let site = format!("{MINIMAL}\n[sources]\nextra_args = [\"--x\"]\n");
    let v = plan_of(&site, ROBOT_LIST, "other");
    assert_eq!(
        fetch_argvs(&v),
        [
            vec!["eb", "A-1.eb", "--fetch", "--robot", "--robot", "--x"],
            vec![
                "eb",
                "B-1.eb",
                "--fetch",
                "--robot",
                "--robot=/opt/ec",
                "--x"
            ],
            vec![
                "eb",
                "C-1.eb",
                "--fetch",
                "--robot",
                "--robot=/opt/ec",
                "--robot-paths=/opt/x:",
                "--x"
            ],
            vec!["eb", "D-1.eb", "--fetch", "--robot", "-r", "--x"],
        ]
    );
}

#[test]
fn disable_robot_in_extra_args_fetches_own_sources_only() {
    let site = format!("{MINIMAL}\n[sources]\nextra_args = [\"--disable-robot\"]\n");
    let v = plan_of(&site, ROBOT_LIST, "other");
    assert_eq!(
        fetch_argvs(&v),
        [
            vec!["eb", "A-1.eb", "--fetch", "--disable-robot"],
            vec![
                "eb",
                "B-1.eb",
                "--fetch",
                "--robot-paths=/opt/ec:",
                "--disable-robot"
            ],
            vec![
                "eb",
                "C-1.eb",
                "--fetch",
                "--robot-paths=/opt/ec:/opt/x:",
                "--disable-robot"
            ],
            vec!["eb", "D-1.eb", "--fetch", "-r", "--disable-robot"],
        ]
    );
    // the build keeps the line's own options
    let b = argv_of(&phase(&v, "build")["commands"][1]);
    assert!(b.contains(&"--robot=/opt/ec".to_string()), "{b:?}");
}

#[test]
fn without_robot_keeps_the_last_robot_path() {
    use eb_pipeline::plan::without_robot;
    let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
    assert_eq!(
        without_robot(s(&["--robot", "/a", "-x"]).iter()),
        ["-x", "--robot-paths=/a:"]
    );
    assert_eq!(
        without_robot(s(&["--robot=/a", "--robot=/b", "-x"]).iter()),
        ["-x", "--robot-paths=/b:"]
    );
    assert_eq!(
        without_robot(s(&["--robot=/a", "--robot"]).iter()),
        Vec::<String>::new()
    );
    assert_eq!(
        without_robot(s(&["--robot-paths=:/x", "--robot=/a:/b"]).iter()),
        ["--robot-paths=/a:/b::/x"]
    );
}

#[test]
fn shard_command_runs_inside_the_module_wrapper() {
    let site = format!("{MINIMAL}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n")
        .replace("init = []", "init = [\"EESSI/2026.06\"]");
    let v = plan_of(&site, "Foo-1.0.eb\n", "other");
    let a = argv_of(&phase(&v, "shard")["commands"][0]);
    let i = a
        .windows(3)
        .position(|w| w == ["exec", "modules", "--"])
        .unwrap_or_else(|| panic!("no module wrapper in {a:?}"));
    assert_eq!(a[i + 3..i + 6], ["eb-stack", "stack", "shard"]);
}

#[test]
fn plan_gives_each_staged_line_its_own_run_id() {
    let d = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(d.path().join("all/Foo")).unwrap();
    std::fs::write(d.path().join("all/Foo/1.0.lua"), "").unwrap();
    let site = format!(
        "{}\n[rebuild]\nstaged = true\n",
        with_target(&format!("modules_root = \"{}\"", d.path().display()))
    );
    let v = plan_of(&site, "Foo-1.0.eb --rebuild\nFoo-1.0.eb -f\n", "other");
    let ids: Vec<String> = phase(&v, "build")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| {
            let a = argv_of(c);
            let i = a.iter().position(|x| x == "--run-id").unwrap();
            a[i + 1].clone()
        })
        .collect();
    let id = |s: &str| {
        use sha2::{Digest, Sha256};
        let d = Sha256::digest(format!("<run-id>-{s}").as_bytes());
        format!(
            "ebp-{}",
            d.iter()
                .take(8)
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        )
    };
    assert_eq!(ids, [id("Foo-1.0"), id("Foo-1.0.2")]);
    assert!(ids.iter().all(|i| i.len() == 20), "{ids:?}");
}

#[test]
fn a_target_build_path_gives_each_target_its_own_build_directory() {
    let site = MINIMAL.replace("/scratch/x/build", "/scratch/x/build/{target}");
    assert!(site::validate(&site::parse(&site).unwrap(), None).is_empty());
    for t in ["cpu", "other"] {
        let v = plan_of(&site, "Foo-1.0.eb\n", t);
        assert_eq!(
            phase(&v, "build")["env"]["EASYBUILD_BUILDPATH"],
            format!("/scratch/x/build/{t}")
        );
        // Without the placeholder every target gets the same build path.
        let v = plan_of(MINIMAL, "Foo-1.0.eb\n", t);
        assert_eq!(
            phase(&v, "build")["env"]["EASYBUILD_BUILDPATH"],
            "/scratch/x/build"
        );
    }
}

#[test]
fn a_target_source_path_gives_each_target_its_own_download_directory() {
    let site = MINIMAL.replace(
        "build_path = \"/scratch/x/build\"",
        "build_path = \"/scratch/x/build\"\nsource_paths = [\"/scratch/x/sources/{target}\", \"/opt/eb/sources\"]",
    ) + "[sources]\n";
    assert!(site::validate(&site::parse(&site).unwrap(), None).is_empty());
    for t in ["cpu", "other"] {
        let v = plan_of(&site, "Foo-1.0.eb\n", t);
        for p in ["sources", "build"] {
            assert_eq!(
                phase(&v, p)["env"]["EASYBUILD_SOURCEPATH"],
                format!("/scratch/x/sources/{t}:/opt/eb/sources"),
                "{p}"
            );
        }
    }
}

#[test]
fn data_downloads_use_the_configured_source_paths() {
    let site = MINIMAL.replace(
        "build_path = \"/scratch/x/build\"",
        "build_path = \"/scratch/x/build\"\nsource_paths = [\"/scratch/x/sources/{target}\", \"/opt/eb/sources\"]",
    ) + "[sources]\n";
    assert!(site::validate(&site::parse(&site).unwrap(), None).is_empty());
    for t in ["cpu", "other"] {
        let v = plan_of(&site, "Foo-1.0.eb\n", t);
        let expect = format!("/scratch/x/sources/{t}:/opt/eb/sources");
        for p in ["sources", "build"] {
            let env = &phase(&v, p)["env"];
            assert_eq!(env["EASYBUILD_SOURCEPATH"], expect, "{p}");
            assert_eq!(env["EASYBUILD_SOURCEPATH_DATA"], expect, "{p}");
        }
    }
}

#[test]
fn work_dir_is_the_target_build_path() {
    let site = with_target(
        "[targets.route]\nkind = \"command\"\ncommand = \"/opt/r/route\"\nargs = [\"--rw\", \"{work_dir}\"]\n",
    )
    .replace("/scratch/x/build", "/scratch/x/build/{target}");
    let s = site::parse(&site).unwrap();
    assert!(site::validate(&s, None).is_empty());
    let t = &resolve::explain(&s, None, Some("other"), None).unwrap()["targets"][0];
    let launch: Vec<String> = serde_json::from_value(t["phases"]["cpu"]["launch"].clone()).unwrap();
    assert_eq!(
        launch[..4],
        ["/opt/r/route", "--rw", "/scratch/x/build/other", "--"]
    );
    assert_eq!(t["env"]["EASYBUILD_BUILDPATH"], "/scratch/x/build/other");
}

#[test]
fn a_target_state_root_gives_each_target_its_own_state_root() {
    let d = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(d.path().join("all/Foo")).unwrap();
    std::fs::write(d.path().join("all/Foo/1.0.lua"), "").unwrap();
    let site = format!(
        "{}\n[rebuild]\nstaged = true\nstate_root = \"/opt/eb/{{target}}/.eb-staged-rebuild\"\n",
        with_target(&format!(
            "site_prefix = \"/opt/eb/other\"\nmodules_root = \"{}\"",
            d.path().display()
        ))
    );
    let s = site::parse(&site).unwrap();
    assert!(site::validate(&s, None).is_empty());
    let v = plan_of(&site, "Foo-1.0.eb --rebuild\n", "other");
    let a = argv_of(&phase(&v, "build")["commands"][0]);
    let i = a.iter().position(|x| x == "--state-root").unwrap();
    assert_eq!(a[i + 1], "/opt/eb/other/.eb-staged-rebuild");
    let e = resolve::explain(&s, None, None, None).unwrap();
    assert_eq!(
        e["targets"][0]["state_root"],
        "/opt/eb/cpu/.eb-staged-rebuild"
    );
    assert_eq!(
        e["targets"][1]["state_root"],
        "/opt/eb/other/.eb-staged-rebuild"
    );
}

#[test]
fn a_staged_line_waits_a_bounded_time_for_the_state_root_lock() {
    let d = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(d.path().join("all/Foo")).unwrap();
    std::fs::write(d.path().join("all/Foo/1.0.lua"), "").unwrap();
    let target = with_target(&format!("modules_root = \"{}\"", d.path().display()));
    for (key, wait) in [
        ("", "600"),
        ("lock_timeout = 45\n", "45"),
        ("lock_timeout = 0\n", "0"),
    ] {
        let site = format!("{target}\n[rebuild]\nstaged = true\n{key}");
        let v = plan_of(&site, "Foo-1.0.eb --rebuild\n", "other");
        let a = argv_of(&phase(&v, "build")["commands"][0]);
        let i = a.iter().position(|x| x == "--lock-timeout").unwrap();
        assert_eq!(a[i + 1], wait, "{key:?}");
        assert_eq!(a[i - 2], "--run-id", "{a:?}");
    }
    let negative = format!("{target}\n[rebuild]\nlock_timeout = -1\n");
    assert!(site::parse(&negative).is_err());
}

#[test]
fn with_gids_eb_pipeline_prepares_a_staged_line_itself() {
    let d = tempfile::tempdir().unwrap();
    for m in ["VASP6/6.5.1-foss-2025a", "Foo/1.0"] {
        std::fs::create_dir_all(d.path().join("all").join(m).parent().unwrap()).unwrap();
        #[allow(clippy::disallowed_methods)]
        std::fs::write(d.path().join(format!("all/{m}.lua")), "").unwrap();
    }
    let target = with_target(&format!("modules_root = \"{}\"", d.path().display()));
    let licences =
        "[licences]\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.gids]\nvasp6 = 4242\n";
    let site = format!("{target}\n[rebuild]\nstaged = true\n{licences}");
    let v = plan_of(
        &site,
        "VASP6-6.5.1-foss-2025a.eb --rebuild\nFoo-1.0.eb --rebuild\n",
        "other",
    );
    let builds: Vec<Vec<String>> = phase(&v, "build")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(argv_of)
        .filter(|a| a.iter().any(|x| x == "--prepare"))
        .collect();
    assert_eq!(builds.len(), 2, "{builds:?}");
    let prepare_of = |n: usize| {
        let a = &builds[n];
        let i = a.iter().position(|x| x == "--prepare").unwrap();
        let end = i + a[i..].iter().position(|x| x == "--").unwrap();
        a[i + 1..end].to_vec()
    };
    let licensed = prepare_of(0);
    assert!(licensed[0].ends_with("eb-pipeline"), "{licensed:?}");
    assert_eq!(
        licensed[1..],
        [
            "--prepare-arg=exec",
            "--prepare-arg=staged-prepare",
            "--prepare-arg=--gid=4242"
        ]
    );
    assert_eq!(
        prepare_of(1)[1..],
        ["--prepare-arg=exec", "--prepare-arg=staged-prepare"]
    );
    // A site's own program wins.
    let own =
        format!("{target}\n[rebuild]\nstaged = true\nprepare = \"/site/prepare\"\n{licences}");
    let v = plan_of(&own, "VASP6-6.5.1-foss-2025a.eb --rebuild\n", "other");
    let a = argv_of(&phase(&v, "build")["commands"][0]);
    let i = a.iter().position(|x| x == "--prepare").unwrap();
    assert_eq!(a[i + 1], "/site/prepare");
    assert!(!a.iter().any(|x| x.starts_with("--prepare-arg")), "{a:?}");
}

#[test]
fn per_target_paths_take_the_target_placeholder_only() {
    let errs = |text: String| site::validate(&site::parse(&text).unwrap(), None);
    let build_path = |p: &str| MINIMAL.replace("/scratch/x/build", p);
    let state_root = |p: &str| {
        format!(
            "{}\n[rebuild]\nstaged = true\nstate_root = \"{p}\"\n",
            with_target("site_prefix = \"/opt/eb/other\"")
        )
    };
    assert!(errs(build_path("/scratch/x/{target}/b-{target}")).is_empty());
    assert_eq!(
        errs(build_path("/scratch/x/{targets}")),
        ["filesystems.build_path: unknown placeholder {targets}; known: {target}, {job_dir}"]
    );
    assert_eq!(
        errs(build_path("/scratch/x/{target")),
        ["filesystems.build_path: unbalanced `{`"]
    );
    let source_paths = |p: &str| {
        MINIMAL.replace(
            "build_path = \"/scratch/x/build\"",
            &format!(
                "build_path = \"/scratch/x/build\"\nsource_paths = [\"/opt/eb/sources\", \"{p}\"]"
            ),
        )
    };
    assert!(errs(source_paths("/scratch/x/sources/{target}")).is_empty());
    assert_eq!(
        errs(source_paths("/scratch/x/{site}")),
        ["filesystems.source_paths: unknown placeholder {site}; known: {target}"]
    );
    assert_eq!(
        errs(MINIMAL.replace("/scratch/x/tmp", "/scratch/x/tmp/{target}")),
        ["filesystems.tmp: {target} expands in filesystems.build_path, filesystems.source_paths and rebuild.state_root only"]
    );
    assert!(errs(state_root("/opt/eb/{target}/state")).is_empty());
    assert_eq!(
        errs(state_root("/opt/eb/{phase}/state")),
        ["rebuild.state_root: unknown placeholder {phase}; known: {target}"]
    );
    assert_eq!(
        errs(MINIMAL.replace(
            "kind = \"slurm\"",
            "kind = \"slurm\"\njob_name_template = \"{project}-{nope}\""
        )),
        ["scheduler.job_name_template: unknown placeholder {nope}; known: {project}, {build}, {phase}, {target}"]
    );
}

/// MINIMAL with a node-local directory per job, which `build_path` uses,
/// and `tmp` set to `tmp`.
fn with_job_dir(tmp: &str) -> String {
    MINIMAL
        .replace(
            "build_path = \"/scratch/x/build\"",
            "job_dir = \"/local/{user}.{job}\"\nbuild_path = \"{job_dir}/build/{target}\"",
        )
        .replace("tmp = \"/scratch/x/tmp\"", &format!("tmp = \"{tmp}\""))
}

#[test]
fn a_job_dir_is_resolved_inside_each_job_before_the_command() {
    let site = with_job_dir("{job_dir}/tmp");
    assert!(site::validate(&site::parse(&site).unwrap(), None).is_empty());
    let v = plan_of(
        &site.replace("init = []", "init = [\"EESSI/2026.06\"]"),
        "Foo-1.0-foss-2025a.eb\n",
        "other",
    );
    let env = &phase(&v, "build")["env"];
    assert_eq!(env["EASYBUILD_BUILDPATH"], "{job_dir}/build/other");
    assert_eq!(env["EASYBUILD_TMPDIR"], "{job_dir}/tmp");
    assert_eq!(env["EB_PIPELINE_JOB_DIR"], "/local/{user}.{job}");
    for c in phase(&v, "build")["commands"].as_array().unwrap() {
        let a = argv_of(c);
        let i = a
            .windows(2)
            .position(|w| w == ["exec", "job-dir"])
            .unwrap_or_else(|| panic!("no job directory wrapper in {a:?}"));
        assert_eq!(
            a[..2],
            ["/opt/slurm/bin/srun", "--job-name=t-production-build"],
            "{a:?}"
        );
        assert_eq!(a[i + 2], "--", "{a:?}");
        assert_eq!(a[i + 4..i + 7], ["exec", "modules", "--"], "{a:?}");
    }
    let without = plan_of(MINIMAL, "Foo-1.0-foss-2025a.eb\n", "other");
    assert!(phase(&without, "build")["env"]
        .get("EB_PIPELINE_JOB_DIR")
        .is_none());
    let a = argv_of(&phase(&without, "build")["commands"][0]);
    assert!(!a.iter().any(|x| x == "job-dir"), "{a:?}");
}

#[test]
fn configs_repo_reaches_commands_without_an_easybuild_prefix() {
    // EasyBuild refuses an EASYBUILD_ variable that names none of its options.
    let site = MINIMAL.replace(
        "log_root = \"/opt/eb/logs\"",
        "log_root = \"/opt/eb/logs\"\nconfigs_repo = \"/opt/easyconfigs-site\"",
    );
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb\n", "other");
    let build = phase(&v, "build");
    let env = build["env"].as_object().unwrap();
    assert_eq!(env["EB_PIPELINE_CONFIGS_REPO"], "/opt/easyconfigs-site");
    assert!(
        !env.keys().any(|k| k == "EASYBUILD_CONFIGS_REPOPATH"),
        "{env:?}"
    );
}

#[test]
fn check_refuses_a_job_dir_that_is_not_the_jobs_own() {
    let errs = |text: String| site::validate(&site::parse(&text).unwrap(), None);
    assert!(errs(with_job_dir("/scratch/x/tmp")).is_empty());
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("{user}.{job}", "{user}")),
        ["filesystems.job_dir: must hold {job}, which makes the directory the job's own"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("{user}.{job}", "{job}.{node}")),
        ["filesystems.job_dir: unknown placeholder {node}; known: {job}, {user}"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("\"/local/", "\"local/")),
        ["filesystems.job_dir: `local/{user}.{job}` is not an absolute path"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("kind = \"slurm\"", "kind = \"local\"")),
        ["filesystems.job_dir: needs scheduler.kind = \"slurm\", found `local`; the Slurm job id names the directory"]
    );
    assert_eq!(
        errs(
            with_job_dir("/scratch/x/tmp")
                .replace("\"{job_dir}/build/{target}\"", "\"/scratch/x/build\"")
        ),
        ["filesystems.job_dir: neither filesystems.build_path nor filesystems.tmp has {job_dir}"]
    );
    assert_eq!(
        errs(MINIMAL.replace("/scratch/x/build", "{job_dir}/build")),
        ["filesystems.build_path: {job_dir} needs filesystems.job_dir"]
    );
    assert_eq!(
        errs(MINIMAL.replace("/scratch/x/tmp", "{job_dir}/tmp")),
        ["filesystems.tmp: {job_dir} needs filesystems.job_dir"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("/opt/eb/logs", "{job_dir}/logs")),
        ["filesystems.log_root: {job_dir} expands in filesystems.build_path and filesystems.tmp only"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/{job}")),
        ["filesystems.tmp: unknown placeholder {job}; known: {job_dir}"]
    );
    assert_eq!(
        errs(with_job_dir("/scratch/x/tmp").replace("{job_dir}/build", "/local/{job}/build")),
        [
            "filesystems.build_path: unknown placeholder {job}; known: {target}, {job_dir}",
            "filesystems.job_dir: neither filesystems.build_path nor filesystems.tmp has {job_dir}"
        ]
    );
    let routed = with_job_dir("/scratch/x/tmp").replace(
        "name = \"other\"",
        "name = \"other\"\n[targets.route]\nkind = \"command\"\ncommand = \"route\"\nargs = [\"--bind={work_dir}\"]",
    );
    assert_eq!(
        errs(routed),
        ["targets.other.route: {work_dir} is filesystems.build_path, whose {job_dir} is resolved inside the job, after the route has started"]
    );
}

#[test]
fn check_refuses_a_job_directory_reached_through_another_placeholder() {
    let errs = |text: String| site::validate(&site::parse(&text).unwrap(), None);
    let msg = "targets.other.route: {work_dir} is filesystems.build_path, whose {job_dir} is resolved inside the job, after the route has started";
    let routed = |extra: &str| {
        with_job_dir("/scratch/x/tmp").replace(
            "name = \"other\"",
            &format!(
                "name = \"other\"\n[targets.route]\nkind = \"command\"\ncommand = \"route\"\n{extra}"
            ),
        )
    };
    assert_eq!(
        errs(routed(
            "runtime_root = \"{work_dir}\"\nargs = [\"--bind={runtime_root}\"]\n"
        )),
        [msg]
    );
    assert_eq!(errs(routed("runtime_root = \"{work_dir}\"\n")), [msg]);
    assert_eq!(
        errs(routed(
            "runtime_root = \"{work_dir}\"\n[targets.route.env]\nBIND = \"{runtime_root}\"\n"
        )),
        [msg]
    );
    assert_eq!(errs(routed("shares_ro = [\"{work_dir}\"]\n")), [msg]);
    assert!(errs(routed(
        "runtime_root = \"/opt/rt\"\nargs = [\"--bind={runtime_root}\"]\n"
    ))
    .is_empty());
    assert!(errs(routed("args = [\"--bind=/local\"]\n")).is_empty());
    // tmp is per job and build_path is not, so the route may name the build path.
    let tmp_only = with_job_dir("{job_dir}/tmp")
        .replace("\"{job_dir}/build/{target}\"", "\"/scratch/x/build\"")
        .replace(
            "name = \"other\"",
            "name = \"other\"\n[targets.route]\nkind = \"command\"\ncommand = \"route\"\nargs = [\"--bind={work_dir}\"]\n",
        );
    let tmp_errs = errs(tmp_only);
    assert!(tmp_errs.is_empty(), "{tmp_errs:?}");
    let command = with_job_dir("/scratch/x/tmp").replace(
        "name = \"other\"",
        "name = \"other\"\n[targets.route]\nkind = \"command\"\ncommand = \"route --bind={work_dir}\"\n",
    );
    assert_eq!(errs(command), [msg]);
}

#[test]
fn a_target_state_root_cannot_split_one_live_tree() {
    // Both targets of MINIMAL install into /opt/eb.
    let site =
        format!("{MINIMAL}\n[rebuild]\nstaged = true\nstate_root = \"/opt/eb/{{target}}/state\"\n");
    let errs = site::validate(&site::parse(&site).unwrap(), None);
    assert_eq!(errs.len(), 1, "{errs:?}");
    assert!(
        errs[0].starts_with("targets.other: ")
            && errs[0].contains("/opt/eb/software")
            && errs[0].contains("targets.cpu"),
        "{errs:?}"
    );
    // One state root for both locks the tree once.
    let shared = site.replace("/opt/eb/{target}/state", "/opt/eb/state");
    assert!(site::validate(&site::parse(&shared).unwrap(), None).is_empty());
    for fix in [
        "site_prefix = \"/opt/eb/other\"",
        "software_root = \"/opt/eb/other/software\"",
        "staged = false",
    ] {
        let fixed = site.replace("name = \"other\"", &format!("name = \"other\"\n{fix}"));
        let errs = site::validate(&site::parse(&fixed).unwrap(), None);
        assert!(errs.is_empty(), "{fix}: {errs:?}");
    }
}

#[test]
fn a_target_name_is_a_directory_name() {
    for bad in [".", ".."] {
        let text = MINIMAL.replace("name = \"other\"", &format!("name = \"{bad}\""));
        let errs = site::validate(&site::parse(&text).unwrap(), None);
        assert!(
            errs.iter()
                .any(|e| e.starts_with(&format!("targets: invalid name `{bad}`;"))),
            "{errs:?}"
        );
    }
    let text = MINIMAL.replace("name = \"other\"", "name = \"a..b\"");
    assert!(site::validate(&site::parse(&text).unwrap(), None).is_empty());
}

#[test]
fn an_init_entry_is_one_module_name() {
    let with_init = |init: &str| MINIMAL.replace("init = []", &format!("init = {init}"));
    let errs = |init: &str| site::validate(&site::parse(&with_init(init)).unwrap(), None);
    for ok in [
        r#"["EasyBuild"]"#,
        r#"["Core/Stack/2026", "EasyBuild/5.1.2", "/opt/site/modules/Extend/1.0"]"#,
        r#"["<eessi-module>/<release>", "EasyBuild", "<eessi-extend-module>"]"#,
    ] {
        assert!(errs(ok).is_empty(), "{ok}: {:?}", errs(ok));
    }
    let refusal = |entry: &str| {
        format!("modules.init: `{entry}` has white space; an entry is one module name, so give each module its own entry")
    };
    assert_eq!(
        errs(r#"["Core/Stack/2026 EasyBuild", "Other/2.0", "module load Extend"]"#),
        [
            refusal("Core/Stack/2026 EasyBuild"),
            refusal("module load Extend")
        ]
    );
    for (toml, entry) in [
        (r#""EasyBuild ""#, "EasyBuild "),
        (r#""\tEasyBuild""#, "\tEasyBuild"),
        (r#""Easy\u00A0Build""#, "Easy\u{a0}Build"),
        (r#"" ""#, " "),
    ] {
        assert_eq!(errs(&format!("[{toml}]")), [refusal(entry)], "{toml}");
    }
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    std::fs::write(&path, with_init(r#"["Core/Stack/2026 EasyBuild"]"#)).unwrap();
    let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
    let err = String::from_utf8(o.stderr).unwrap();
    assert_eq!(o.status.code(), Some(2), "{err}");
    assert!(
        err.lines()
            .any(|l| l == format!("ERROR [check] t: {}", refusal("Core/Stack/2026 EasyBuild"))),
        "{err}"
    );
}

#[test]
fn the_removed_module_shell_keys_are_refused() {
    let with = |key: &str| MINIMAL.replace("init = []", &format!("init = []\n{key} = \"bash\""));
    let errs = |key: &str| site::validate(&site::parse(&with(key)).unwrap(), None);
    assert_eq!(
        errs("shell"),
        ["modules.shell: removed in 0.11.0; eb-pipeline runs no shell around a step, and loads modules through Lmod's JSON interface: drop the key, and set modules.lmod_cmd if a job has no LMOD_CMD"]
    );
    assert_eq!(
        errs("shell_init"),
        ["modules.shell_init: removed in 0.11.0; nothing sources a file before a step: set modules.lmod_cmd if a job has no LMOD_CMD, and build_wrappers for a command that wraps one line's build"]
    );
    assert!(errs("lmod_cmd").is_empty());
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    std::fs::write(&path, with("shell_init")).unwrap();
    let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
    let err = String::from_utf8(o.stderr).unwrap();
    assert_eq!(o.status.code(), Some(2), "{err}");
    assert!(
        err.lines()
            .any(|l| l.starts_with("ERROR [check] t: modules.shell_init: removed in 0.11.0")),
        "{err}"
    );
}

#[test]
fn a_forced_line_gets_f_in_a_copy_the_shard_phase_reads() {
    let d = tempfile::tempdir().unwrap();
    let s = d.path().join("site.toml");
    let l = d.path().join("l.txt");
    std::fs::write(&s, MINIMAL).unwrap();
    std::fs::write(&l, "Foo-1.0.eb\nBar-1.0.eb --rebuild\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args([
            "--target",
            "other",
            "--build-type",
            "bt",
            "--force",
            "Bar-1.0.eb",
        ])
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{err}");
    assert!(err.contains("forced: Bar-1.0.eb --rebuild -f"), "{err}");
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let text = v.to_string();
    assert!(text.contains("Bar-1.0.eb"), "{text}");
    let bad = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args([
            "--target",
            "other",
            "--build-type",
            "bt",
            "--force",
            "Bar;rm.eb",
        ])
        .output()
        .unwrap();
    assert_eq!(bad.status.code(), Some(78));
}

#[test]
fn environment_names_variables_once_and_in_one_list() {
    let errs = |extra: &str| {
        site::validate(
            &site::parse(&format!("{MINIMAL}\n[environment]\n{extra}")).unwrap(),
            None,
        )
    };
    assert!(errs("refuse = [\"LD_PRELOAD\"]\ndrop = [\"PYTHONPATH\"]\n").is_empty());
    assert_eq!(
        errs("refuse = [\"LD-PRELOAD\"]\n"),
        ["environment.refuse: `LD-PRELOAD` is not a variable name"]
    );
    assert_eq!(
        errs("refuse = [\"A\"]\ndrop = [\"A\"]\n"),
        ["environment.drop: `A` is in environment.refuse too"]
    );
}

#[test]
fn a_slurm_launch_names_its_program_by_path() {
    let errs = |launch: &str| {
        site::validate(
            &site::parse(
                &MINIMAL.replace(&format!("launch = \"{}\"\n", "/opt/slurm/bin/srun"), launch),
            )
            .unwrap(),
            None,
        )
    };
    assert_eq!(
        errs(""),
        ["scheduler.launch: required with kind = \"slurm\""]
    );
    assert_eq!(
        errs("launch = \"srun --overlap\"\n"),
        ["scheduler.launch: `srun` is not an absolute path; no program is looked up on PATH"]
    );
    assert!(errs("launch = \"/usr/bin/srun --overlap\"\n").is_empty());
    // A local scheduler launches nothing.
    let local = MINIMAL
        .replace("kind = \"slurm\"", "kind = \"local\"")
        .replace("launch = \"/opt/slurm/bin/srun\"\n", "");
    assert!(site::validate(&site::parse(&local).unwrap(), None)
        .iter()
        .all(|e| !e.starts_with("scheduler.launch")));
}

#[test]
fn easyconfigs_url_needs_a_repository() {
    let errs = |extra: &str| {
        site::validate(
            &site::parse(&format!("{MINIMAL}\n[shards]\nenabled = false\n{extra}")).unwrap(),
            None,
        )
    };
    assert_eq!(
        errs("easyconfigs_url = \"https://m/ec.git\"\n"),
        ["shards.easyconfigs_url: needs easyconfigs_repo"]
    );
    assert_eq!(
        errs("easyconfigs_url = \"https://m/ec.git\"\neasyconfigs_repo = \"/c/ec.git\"\nplanning_robot_paths = true\n"),
        ["shards.easyconfigs_url: needs shards.git, the absolute path of git"]
    );
    assert_eq!(
        errs("easyconfigs_url = \"https://m/ec.git\"\neasyconfigs_repo = \"/c/ec.git\"\nplanning_robot_paths = true\ngit = \"git\"\n"),
        ["shards.git: not an absolute path; no program is looked up on PATH"]
    );
    assert_eq!(
        errs("easyconfigs_fallback_urls = [\"https://u/ec.git\"]\n"),
        ["shards.easyconfigs_fallback_urls: has no effect without easyconfigs_url"]
    );
}

#[test]
fn an_abi_probe_is_a_program_not_a_shell_line() {
    let with = |probe: &str| {
        format!(
            "{MINIMAL}\n[watch.abi_drift]\nenabled = true\n[watch.abi_drift.probe]\nglibc = {probe}\n[watch.abi_drift.providers]\nglibc = [\"glibc-2.39.eb\"]\n"
        )
    };
    let errs = |probe: &str| site::validate(&site::parse(&with(probe)).unwrap(), None);
    assert!(errs(r#"["ldd", "--version"]"#).is_empty());
    assert_eq!(
        errs(r#""ldd --version | head -1""#),
        ["watch.abi_drift.probe.glibc: a string, a shell command line, was removed in 0.11.0; eb-pipeline runs no shell: give the program and its arguments as an array, such as [\"ldd\", \"--version\"]"]
    );
    assert_eq!(
        errs("[]"),
        ["watch.abi_drift.probe.glibc: command must not be empty"]
    );
}

#[test]
fn a_build_wrapper_runs_one_line_and_not_the_others() {
    let site = format!("{MINIMAL}\n[build_wrappers]\n\"Foo-1.0.eb\" = [\"bash\", \"wrap.sh\"]\n");
    assert!(site::validate(&site::parse(&site).unwrap(), None).is_empty());
    let v = plan_of(&site, "Foo-1.0.eb\nBar-1.0.eb\n", "other");
    let cmds = phase(&v, "build")["commands"].clone();
    let foo = argv_of(&cmds[0]);
    let at = foo.iter().position(|w| w == "bash").unwrap();
    assert_eq!(
        foo[at..at + 4],
        ["bash", "wrap.sh", "eb", "Foo-1.0.eb"],
        "{foo:?}"
    );
    let bar = argv_of(&cmds[1]);
    assert!(!bar.iter().any(|w| w == "wrap.sh"), "{bar:?}");
    let bad = format!("{MINIMAL}\n[build_wrappers]\n\"sub/Foo.eb\" = []\n");
    let e = site::validate(&site::parse(&bad).unwrap(), None);
    assert!(
        e.iter()
            .any(|e| e.contains("is not an easyconfig file name")),
        "{e:?}"
    );
    assert!(e.iter().any(|e| e.contains("names no command")), "{e:?}");
}

#[test]
fn a_force_left_in_the_list_is_refused_but_run_force_is_not() {
    let site = format!(
        "{MINIMAL}\n[list]\nallowed_options = [\"--rebuild\", \"-f\"]\nrefuse_written = [\"-f\"]\n"
    );
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    std::fs::write(&path, &site).unwrap();
    let plan = |text: &str, extra: &[&str]| {
        let list = d.path().join("l.txt");
        std::fs::write(&list, text).unwrap();
        bin()
            .args([
                "plan",
                "--target",
                "other",
                "--build-type",
                "production",
                "--list",
            ])
            .arg(&list)
            .arg("--site")
            .arg(&path)
            .args(extra)
            .output()
            .unwrap()
    };
    let o = plan("Foo-1.0.eb -f\n", &[]);
    let err = String::from_utf8(o.stderr).unwrap();
    assert_eq!(o.status.code(), Some(78), "{err}");
    assert!(
        err.contains("build list line `Foo-1.0.eb -f`: `-f` is written in the list"),
        "{err}"
    );
    let o = plan("Foo-1.0.eb\n", &["--force", "Foo-1.0.eb"]);
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
}

#[test]
fn a_build_wrapper_on_a_staged_rebuild_is_refused() {
    let site = format!(
        "{MINIMAL}\n[rebuild]\nstaged = true\n[build_wrappers]\n\"Foo-1.0.eb\" = [\"bash\", \"wrap.sh\"]\n"
    );
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0.eb --rebuild\n").unwrap();
    let path = d.path().join("site.toml");
    std::fs::write(&path, &site).unwrap();
    let o = bin()
        .args([
            "plan",
            "--target",
            "other",
            "--build-type",
            "production",
            "--list",
        ])
        .arg(&list)
        .arg("--site")
        .arg(&path)
        .output()
        .unwrap();
    let err = String::from_utf8(o.stderr).unwrap();
    assert_ne!(o.status.code(), Some(0), "{err}");
    assert!(
        err.contains("build_wrappers names a wrapper for a line that is a staged rebuild"),
        "{err}"
    );
}

#[test]
fn eessi_site_install_refuses_split_install_vars() {
    let errs = |text: &str| -> Vec<String> {
        site::validate(&site::parse(text).unwrap(), None)
            .into_iter()
            .filter(|e| e.starts_with("filesystems.export_install_vars: `split`"))
            .collect()
    };
    let site =
        format!("{MINIMAL}\n[modules.eessi]\nsite_install = true\n[rebuild]\nstaged = true\n");
    // Staged targets need no roots of their own: the node gives them.
    let all = site::validate(&site::parse(&site).unwrap(), None);
    assert!(
        all.iter()
            .all(|e| !e.contains("software_root") && !e.contains("export_install_vars")),
        "{all:?}"
    );
    let split = site.replace(
        "install_root = \"/opt/eb\"",
        "install_root = \"/opt/eb\"\nexport_install_vars = \"split\"",
    );
    let e = errs(&split);
    assert_eq!(e.len(), 1, "{e:?}");
    assert!(e[0].contains("use `single`"), "{e:?}");
    assert!(errs(&split.replace("site_install = true", "site_install = false")).is_empty());
}

#[test]
fn explain_names_the_eessi_extend_install_path() {
    let site = format!("{MINIMAL}\n[modules.eessi]\nsite_install = true\n").replace(
        "name = \"other\"",
        "name = \"other\"\nsite_prefix = \"/opt/site/\"\ncpu_target = \"x86_64/amd/zen4\"\naccel_target = \"accel/nvidia/cc90\"",
    );
    let note = |text: &str| {
        let s = site::parse(text).unwrap();
        resolve::explain(&s, None, Some("other"), None).unwrap()["targets"][0]["install_note"]
            .clone()
    };
    assert_eq!(
        note(&site),
        "EESSI-extend replaces EASYBUILD_INSTALLPATH when it loads: \
         /opt/site/versions/<release>/software/linux/x86_64/amd/zen4, \
         plus `/accel/nvidia/cc90` for an NVIDIA target when EESSI_ACCELERATOR_INSTALL is set"
    );
    let cpu_only = site.replace(
        "accel_target = \"accel/nvidia/cc90\"",
        "accel_target = \"\"",
    );
    assert!(note(&cpu_only)
        .as_str()
        .unwrap()
        .ends_with("/linux/x86_64/amd/zen4"));
    let split = site.replace(
        "install_root = \"/opt/eb\"",
        "install_root = \"/opt/eb\"\nexport_install_vars = \"split\"",
    );
    assert!(note(&split).is_null());
    assert!(note(&site.replace("site_install = true", "site_install = false")).is_null());
    assert!(note(MINIMAL).is_null());
}

#[test]
fn eessi_template_roots_sit_under_the_eessi_extend_path() {
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let s = site::parse(&text).unwrap();
    let v = resolve::explain(&s, None, None, None).unwrap();
    for t in v["targets"].as_array().unwrap() {
        let base = format!(
            "{}/versions/<release>/software/linux/",
            t["site_prefix"].as_str().unwrap()
        );
        let note = t["install_note"].as_str().unwrap();
        assert!(note.contains(&format!("loads: {base}")), "{note}");
        let mut install = format!("{base}<cpu_target>");
        if t["accel_target"].as_str().is_some_and(|v| !v.is_empty()) {
            install.push_str("/<accel_target>");
        }
        let sw = t["software_root"].as_str().unwrap();
        let md = t["modules_root"].as_str().unwrap();
        assert_eq!(sw, format!("{install}/software"));
        assert_eq!(md, format!("{install}/modules"));
    }
}

#[test]
fn eessi_template_targets_have_a_build_path_and_a_state_root_each() {
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let s = site::parse(&text).unwrap();
    let v = resolve::explain(&s, None, None, None).unwrap();
    let targets = v["targets"].as_array().unwrap();
    assert_eq!(targets.len(), 4);
    for t in targets {
        let name = t["name"].as_str().unwrap();
        assert_eq!(
            t["env"]["EASYBUILD_BUILDPATH"],
            format!("/scratch/<build-user>/build/{name}")
        );
        assert_eq!(t["site_prefix"], format!("/opt/eb/{name}"));
        assert_eq!(
            t["state_root"],
            format!("/opt/eb/{name}/.eb-staged-rebuild")
        );
    }
}

#[test]
fn plan_leaves_a_rebuild_line_to_the_build_node_to_decide() {
    // The modules root may be under a link that resolves per node, so the
    // planner does not look for the module file: the build command does.
    let site = format!("{MINIMAL}\n[rebuild]\nstaged = true\n");
    let v = plan_of(&site, "Foo-1.0.eb --rebuild\nBar-1.0.eb\n", "other");
    let cmds = phase(&v, "build")["commands"].clone();
    let a = argv_of(&cmds[0]);
    let at = a.windows(2).position(|w| w == ["exec", "rebuild"]).unwrap();
    assert_eq!(a[at + 2], "--module");
    assert_eq!(a[at + 3], "/opt/eb/modules/all/Foo/1.0");
    assert_eq!(a[at + 4], "--mode-file");
    assert!(a[at + 5].ends_with("/Foo-1.0.rebuild-mode"), "{a:?}");
    assert_eq!(a.iter().filter(|w| *w == "eb").count(), 1);
    assert!(cmds[0]["note"]
        .as_str()
        .unwrap()
        .starts_with("a staged rebuild when the build node has the module file"));
    assert!(cmds[1].get("note").is_none());
    let off = plan_of(MINIMAL, "Foo-1.0.eb --rebuild\n", "other");
    assert!(phase(&off, "build")["commands"][0].get("note").is_none());
}

#[test]
fn installed_modules_dirs_from_env_plans_placeholders() {
    let site = format!(
        "{MINIMAL}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\ninstalled_modules_dirs = [\"/opt/m\"]\ninstalled_modules_dirs_from_env = [\"MODS_A\", \"MODS_B\"]\n"
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let a = argv_of(&phase(&v, "shard")["commands"][0]);
    let dirs: Vec<&String> = a
        .iter()
        .zip(a.iter().skip(1))
        .filter(|(f, _)| *f == "--installed-modules-dir")
        .map(|(_, d)| d)
        .collect();
    assert_eq!(dirs, ["/opt/m", "${MODS_A}", "${MODS_B}"]);
    let bad = site.replace("\"MODS_A\"", "\"1-x\"");
    let s = site::parse(&bad).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("installed_modules_dirs_from_env")));
}

#[test]
fn shard_robot_paths_and_commit_repository_come_from_the_site() {
    let site = format!(
        "{MINIMAL}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\neasyconfigs_from_env = [\"ROBOT_REVERSED\"]\neasyconfigs_repo = \"/opt/easyconfigs.git\"\nbuild_robot_paths_from_env = [\"ROBOT\"]\n"
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let a = argv_of(&phase(&v, "shard")["commands"][0]);
    let values = |flag: &str| -> Vec<String> {
        a.iter()
            .zip(a.iter().skip(1))
            .filter(|(f, _)| *f == flag)
            .map(|(_, d)| d.clone())
            .collect()
    };
    assert_eq!(values("--easyconfigs"), ["/opt/ec", "${ROBOT_REVERSED}"]);
    assert_eq!(values("--easyconfigs-repo"), ["/opt/easyconfigs.git"]);
    assert_eq!(values("--build-robot-path"), ["${ROBOT}"]);
    assert!(a.iter().any(|x| x == "--materialize"), "{a:?}");

    let check = |text: &str, wanted: &str| {
        let s = site::parse(text).unwrap();
        let errors = site::validate(&s, None);
        assert!(
            errors.iter().any(|e| e.contains(wanted)),
            "{wanted}: {errors:?}"
        );
    };
    check(
        &site.replace("build_robot_paths_from_env = [\"ROBOT\"]\n", ""),
        "shards.easyconfigs_repo: needs build_robot_paths_from_env",
    );
    check(
        &site.replace("easyconfigs_repo = \"/opt/easyconfigs.git\"\n", ""),
        "shards.build_robot_paths_from_env: has no effect without easyconfigs_repo",
    );
    check(
        &site.replace("\"/opt/easyconfigs.git\"", "\"easyconfigs.git\""),
        "shards.easyconfigs_repo: `easyconfigs.git` is not an absolute path",
    );
    check(
        &site.replace(
            "\"ROBOT_REVERSED\"",
            "\"ROBOT_REVERSED\", \"ROBOT_REVERSED\"",
        ),
        "shards.easyconfigs_from_env: duplicate variable `ROBOT_REVERSED`",
    );
    check(
        &site.replace("[\"ROBOT\"]", "[\"1-x\"]"),
        "shards.build_robot_paths_from_env: `1-x` is not a variable name",
    );
    // the trees from the environment alone satisfy count >= 2
    let only_env = site.replace("easyconfigs = [\"/opt/ec\"]\n", "");
    let s = site::parse(&only_env).unwrap();
    assert!(
        !site::validate(&s, None)
            .iter()
            .any(|e| e.contains("shards.easyconfigs:")),
        "trees from the environment count"
    );
}

#[test]
fn eessi_site_prefix_follows_the_install_prefix() {
    let site = MINIMAL.replace(
        "[modules]\ninit = []",
        "[modules]\ninit = []\n[modules.eessi]\nsite_install = true\n",
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let env = &phase(&v, "build")["env"];
    assert_eq!(env["EASYBUILD_INSTALLPATH"], "/opt/eb");
    assert_eq!(env["EESSI_SITE_SOFTWARE_PREFIX"], "/opt/eb");
    assert_eq!(env["EESSI_SITE_INSTALL"], "1");

    let site = site.replace(
        "name = \"cpu\"",
        "name = \"cpu\"\nsite_prefix = \"/srv/site\"",
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let env = &phase(&v, "build")["env"];
    assert_eq!(env["EASYBUILD_INSTALLPATH"], "/srv/site");
    assert_eq!(env["EESSI_SITE_SOFTWARE_PREFIX"], "/srv/site");

    // Without the EESSI table the variable is not exported.
    let v = plan_of(MINIMAL, "Foo-1.0.eb\n", "cpu");
    assert!(phase(&v, "build")["env"]
        .get("EESSI_SITE_SOFTWARE_PREFIX")
        .is_none());
}

#[test]
fn plan_and_run_refuse_a_saved_shard_plan_without_units() {
    let d = tempfile::tempdir().unwrap();
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0-foss-2025a.eb\n").unwrap();
    let sp = d.path().join("shards");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(sp.join("plan.json"), b"{\"shards\":[]}\n").unwrap();

    for command in ["plan", "run"] {
        let mut process = bin();
        process
            .arg(command)
            .arg("--site")
            .arg(example("eessi-site.toml"))
            .arg("--list")
            .arg(&list)
            .args(["--target", "cpu-a", "--build-type", "production"])
            .arg("--shard-plan")
            .arg(&sp);
        if command == "run" {
            process.arg("--dry-run");
        }
        let output = process.output().unwrap();
        assert_eq!(output.status.code(), Some(1), "{command}");
        assert_eq!(output.stdout, b"", "{command}");
        assert_eq!(
            output.stderr,
            format!(
                "ERROR [main] -: {} contains no build units\n",
                sp.join("plan.json").display()
            )
            .as_bytes(),
            "{command}"
        );
    }
}

#[test]
fn the_site_installs_guide_gives_users_the_prefix_and_target_builds_install_for() {
    let howto = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("docs/orgmode/howto");
    let o = bin()
        .args(["explain", "--format", "json", "--site"])
        .arg(howto.join("site-installs/site.toml"))
        .output()
        .unwrap();
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    let r: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let targets = r["targets"].as_array().unwrap();
    assert_eq!(targets.len(), 2);
    for t in targets {
        assert_eq!(
            t["env"]["EESSI_SITE_SOFTWARE_PREFIX"], t["site_prefix"],
            "{t}"
        );
        assert_eq!(
            t["env"]["EESSI_SOFTWARE_SUBDIR_OVERRIDE"], t["cpu_target"],
            "{t}"
        );
    }

    let guide = howto.join("site-installs.org");
    let page = std::fs::read_to_string(&guide).unwrap();
    let text = page.split_whitespace().collect::<Vec<_>>().join(" ");
    for needed in [
        "Without the variable, it takes the =host_injections= tree",
        "With eessi-arch-guard as the Slurm =TaskProlog=, that is the target the guard selects",
        "printenv EESSI_SOFTWARE_SUBDIR",
        "Set the target's prefix before EESSI loads",
        "export EESSI_SITE_SOFTWARE_PREFIX=/opt/site/zen4",
        "keeps it on the nodes of another",
    ] {
        assert!(
            text.contains(needed),
            "{} lacks `{needed}`",
            guide.display()
        );
    }
}

#[test]
fn the_log_root_reference_names_the_stamp_and_the_target() {
    let text = eb_pipeline::schema::reference();
    assert!(text.contains("<log_root>/<log-stamp>/<target>/"), "{text}");
}

#[test]
fn the_eessi_template_has_one_default_target() {
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let site = site::parse(&text).unwrap();
    let defaults: Vec<_> = site
        .targets
        .iter()
        .filter(|t| t.default)
        .map(|t| t.name.as_str())
        .collect();
    assert_eq!(defaults, ["cpu-a"]);
}

#[test]
fn the_eessi_template_shares_the_route_work_directory_writable() {
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let site = site::parse(&text).unwrap();
    let route = site.target("gpu-a").unwrap().route.as_ref().unwrap();
    assert!(!route.shares_ro.iter().any(|path| path == "{work_dir}"));
    assert!(route.shares_rw.iter().any(|path| path == "{work_dir}"));
}

#[test]
fn eessi_example_exercises_the_target_keys() {
    let list = "<Name>-1.0.eb\nB-1.0.eb --only-targets=gpu-b\nC-1.0.eb --only-targets=gpu-a,gpu-b --rebuild\n";
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let v = plan_of(&text, list, "gpu-a");
    assert_eq!(build_names(&v), ["build:<Name>-1.0", "build:C-1.0"]);
    assert_eq!(v["deselected"][0]["easyconfig"], "B-1.0.eb");
    let build = phase(&v, "build")["commands"][0].clone();
    assert!(!argv_of(&build).iter().any(|a| a.contains("--only-targets")));
    let src = phase(&v, "sources")["commands"][0].clone();
    assert_eq!(src["env"]["OPTARCH"], "<gpu-value>");
    assert!(src["env"]["EB_PIPELINE_FETCH_PROFILE"]
        .as_str()
        .unwrap()
        .contains("\"retries\":3"));
    assert_eq!(src["env"]["EB_PIPELINE_HW_MODEL"], "1");
    // other targets plan every line
    let v = plan_of(&text, list, "cpu-a");
    assert_eq!(v["lines"], 3);
    assert_eq!(build_names(&v).len(), 3);
}

#[test]
fn eessi_targets_take_eessi_subdirectory_forms() {
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    let errors = |t: &str| site::validate(&site::parse(t).unwrap(), None);
    for (from, to) in [
        ("x86_64/<vendor>/<uarch>", "aarch64/neoverse_v1"),
        ("x86_64/<vendor>/<uarch>", "riscv64/spacemit/x60"),
        ("accel/nvidia/cc90", "accel/amd/gfx90a"),
        ("accel/nvidia/cc90", ""),
    ] {
        let e = errors(&text.replacen(from, to, 1));
        assert!(e.is_empty(), "{to}: {e:?}");
    }
    for (from, to, key) in [
        ("x86_64/<vendor>/<uarch>", "<vendor>/<uarch>", "cpu_target"),
        ("x86_64/<vendor>/<uarch>", "x86_64", "cpu_target"),
        ("x86_64/<vendor>/<uarch>", "x86_64//zen4", "cpu_target"),
        (
            "x86_64/<vendor>/<uarch>",
            "x86_64/amd/zen4/extra",
            "cpu_target",
        ),
        ("accel/nvidia/cc90", "nvidia/cc90", "accel_target"),
        ("accel/nvidia/cc90", "accel/nvidia/9.0", "accel_target"),
        ("accel/nvidia/cc90", "accel/amd/gfx", "accel_target"),
    ] {
        let e = errors(&text.replacen(from, to, 1));
        assert!(
            e.iter()
                .any(|m| m.contains(key) && m.contains(&format!("`{to}`"))),
            "{to}: {e:?}"
        );
    }
    let plain = text
        .replacen("x86_64/<vendor>/<uarch>", "<vendor>/<uarch>", 1)
        .replacen("accel/nvidia/cc90", "<accel>/<model>", 1)
        .replace("[modules.eessi]\n", "[modules.eessi]\nenabled = false\n");
    assert_eq!(errors(&plain), Vec::<String>::new());
}

#[test]
fn check_warns_when_unuse_path_strands_the_first_init_module() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    for (init, warns) in [
        ("[\"EasyBuild\"]", true),
        ("[\"/opt/modules/EESSI/2026.06.lua\", \"EasyBuild\"]", false),
    ] {
        let site = MINIMAL.replace("init = []", &format!("init = {init}\nunuse_path = true"));
        std::fs::write(&path, site).unwrap();
        let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
        let err = String::from_utf8(o.stderr).unwrap();
        assert_eq!(o.status.code(), Some(0), "{err}");
        assert_eq!(err.contains("modules.unuse_path"), warns, "{init}: {err}");
    }
    for f in ["small-cluster.toml", "eessi-site.toml"] {
        let o = bin()
            .args(["check", "--site"])
            .arg(example(f))
            .output()
            .unwrap();
        let err = String::from_utf8(o.stderr).unwrap();
        assert!(!err.contains("modules.unuse_path"), "{f}: {err}");
    }
}

#[test]
fn template_roles_start_one_task() {
    for f in ["small-cluster.toml", "eessi-site.toml"] {
        let v: toml::Value = toml::from_str(&std::fs::read_to_string(example(f)).unwrap()).unwrap();
        let mut tables = vec![&v["phase_defaults"]];
        for t in v["targets"].as_array().unwrap() {
            tables.extend(t.get("phases"));
        }
        for (role, args) in tables.iter().flat_map(|t| t.as_table().unwrap()) {
            let args = args.as_str().unwrap();
            assert!(args.contains("--ntasks-per-node=1"), "{f} {role}: {args}");
        }
    }
    let v: toml::Value =
        toml::from_str(&std::fs::read_to_string(example("small-cluster.toml")).unwrap()).unwrap();
    let mut roles: Vec<&String> = v["phase_defaults"].as_table().unwrap().keys().collect();
    roles.sort();
    assert_eq!(roles, ["build", "cache", "cpu", "plan", "short"]);
}

fn shard_list_arg(v: &serde_json::Value) -> String {
    let a = argv_of(&phase(v, "shard")["commands"][0]);
    let i = a.iter().position(|x| x == "--build-list").unwrap();
    a[i + 1].clone()
}

#[test]
fn shards_refuse_a_line_whose_words_are_not_its_arguments() {
    let site_text = format!("{MINIMAL}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let d = tempfile::tempdir().unwrap();
    let s = d.path().join("site.toml");
    let l = d.path().join("in.yml");
    std::fs::write(&s, site_text).unwrap();
    std::fs::write(
        &l,
        "easyconfigs:\n  - x.eb:\n      options:\n        accept-eula-for: 'A B'\n",
    )
    .unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(2),
        "stdout {}\nstderr {}",
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    );
    let err = String::from_utf8_lossy(&o.stderr);
    assert!(
        err.contains("stack shard reads words split on white space"),
        "{err}"
    );

    // The same line without shards is the argument the build runs.
    let plain = d.path().join("site-plain.toml");
    std::fs::write(&plain, MINIMAL).unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&plain)
        .arg("--list")
        .arg(&l)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let args = argv_of(&phase(&v, "build")["commands"][0]);
    assert!(
        args.iter().any(|a| a == "--accept-eula-for=A B"),
        "{args:?}"
    );

    // A build list the operator quoted is the same mismatch.
    let quoted = d.path().join("quoted.list");
    std::fs::write(&quoted, "Foo-1.0.eb '--comment=hello world'\n").unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&quoted)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    assert!(
        String::from_utf8_lossy(&o.stderr).contains("stack shard reads words split on white space")
    );

    // A parenthesis is not a quote. The word stays bare, so both readers agree.
    let bare = d.path().join("bare.yml");
    std::fs::write(
        &bare,
        "easyconfigs:\n  - x.eb:\n      options:\n        filter-deps: \"foo(bar)\"\n",
    )
    .unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&bare)
        .args(["--target", "other", "--build-type", "production"])
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let args = argv_of(&phase(&v, "build")["commands"][0]);
    assert!(
        args.iter().any(|a| a == "--filter-deps=foo(bar)"),
        "{args:?}"
    );
}

#[test]
fn plan_shards_the_selected_list_and_counts_it() {
    let site = format!(
        "{}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n",
        with_target(
            "[targets.select]\noption = \"--only-targets\"\nvalue = \"other\"\nwhen_absent = \"none\"\n"
        )
    );
    let v = plan_of(&site, SELECT_LIST, "other");
    let list = shard_list_arg(&v);
    assert!(list.ends_with("/selected-other.list"), "{list}");
    assert_eq!(v["selected_list"], list);
    assert_eq!(v["selected"], 2);
    assert_eq!(v["lines"], 5);
    assert_eq!(build_names(&v), ["build:B-1.0", "build:C-1.0"]);
}

#[test]
fn plan_without_selection_shards_the_list_as_given() {
    let site = format!("{MINIMAL}\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    assert!(shard_list_arg(&v).ends_with("/l.txt"));
    assert!(v.get("selected").is_none());
    assert!(v.get("selected_list").is_none());
}

#[test]
fn checks_phase_names_the_site_test_command() {
    let site = format!("{MINIMAL}\n[checks]\ncommand = \"/opt/reframe -c /opt/checks -r\"\n");
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let ph = phase(&v, "checks");
    assert_eq!(ph["status"], "planned");
    assert_eq!(ph["role"], "short");
    let argv = argv_of(&ph["commands"][0]);
    assert!(argv.iter().any(|a| a == "/opt/reframe"), "{argv:?}");
    assert!(argv.iter().any(|a| a == "/opt/checks"), "{argv:?}");
    assert!(argv.iter().any(|a| a == "-r"), "{argv:?}");
    let env = &ph["commands"][0]["env"];
    assert_eq!(env["EB_PIPELINE_CHECK_RUN_ID"], "<run-id>");
    assert_eq!(env["EB_PIPELINE_CHECK_STAGED"], "0");
    assert!(env["EB_PIPELINE_CHECK_SOFTWARE"]
        .as_str()
        .unwrap()
        .ends_with("/software"));
    assert!(env["EB_PIPELINE_CHECK_MODULES"]
        .as_str()
        .unwrap()
        .ends_with("/modules"));
    assert_eq!(
        env["EB_PIPELINE_CHECK_LOG_DIR"],
        "/opt/eb/logs/<log-stamp>/cpu"
    );

    let plain = plan_of(MINIMAL, "Foo-1.0.eb\n", "cpu");
    assert_eq!(phase(&plain, "checks")["status"], "not configured");
    assert_eq!(phase(&plain, "checks")["reason"], "not configured");

    let staged = format!("{MINIMAL}\n[checks]\ncommand = \"/opt/reframe\"\nwhen = \"staged\"\n");
    let v = plan_of(&staged, "Foo-1.0.eb\n", "cpu");
    assert_eq!(phase(&v, "checks")["status"], "not configured");
    assert_eq!(
        phase(&v, "checks")["reason"],
        "no staged rebuild in this list"
    );

    let bad = format!("{MINIMAL}\n[checks]\ncommand = \"/opt/reframe\"\nwhen = \"always\"\n");
    let s = site::parse(&bad).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("checks.when")));

    let quoted = format!("{MINIMAL}\n[checks]\ncommand = \"/opt/reframe -c '\"\n");
    let s = site::parse(&quoted).unwrap();
    assert!(site::validate(&s, None)
        .iter()
        .any(|e| e.contains("checks.command")));
}

#[test]
fn checks_when_staged_plans_only_an_installed_rebuild() {
    let d = tempfile::tempdir().unwrap();
    let modules = d.path().join("modules");
    let lua = modules.join("all/Foo/1.0-foss-2025a.lua");
    std::fs::create_dir_all(lua.parent().unwrap()).unwrap();
    std::fs::write(&lua, "-- module\n").unwrap();
    let site = format!(
        "{MINIMAL}\n[rebuild]\nstaged = true\n[checks]\ncommand = \"/opt/reframe\"\nwhen = \"staged\"\n"
    )
    .replace(
        "name = \"cpu\"\n",
        &format!("name = \"cpu\"\nmodules_root = \"{}\"\n", modules.display()),
    );
    let v = plan_of(&site, "Foo-1.0-foss-2025a.eb --rebuild\n", "cpu");
    let ph = phase(&v, "checks");
    assert_eq!(ph["status"], "planned");
    assert_eq!(ph["commands"][0]["env"]["EB_PIPELINE_CHECK_STAGED"], "1");
    assert!(argv_of(&ph["commands"][0])
        .iter()
        .any(|a| a == "/opt/reframe"));
}

#[test]
fn licence_apply_is_planned_after_each_licensed_line_with_its_group() {
    let site = format!(
        "{MINIMAL}\n[licences]\napply = \"/opt/site/licence-apply --strict\"\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.below_version]\nVASP6 = \"6.6.0\"\n"
    );
    let v = plan_of(
        &site,
        "VASP6-6.5.1-foss-2025a.eb\nVASP6-6.6.1-foss-2025a.eb\nFoo-1.0-foss-2025a.eb\n",
        "other",
    );
    let names: Vec<String> = phase(&v, "build")["commands"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["name"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        names,
        [
            "build:VASP6-6.5.1-foss-2025a",
            "licence-apply:VASP6-6.5.1-foss-2025a",
            "build:VASP6-6.6.1-foss-2025a",
            "licence-apply:VASP6-6.6.1-foss-2025a",
            "build:Foo-1.0-foss-2025a",
        ]
    );
    let c = &phase(&v, "build")["commands"];
    let below = &c[1];
    assert!(argv_of(below).ends_with(&[
        "/opt/site/licence-apply".to_string(),
        "--strict".to_string()
    ]));
    assert_eq!(below["env"]["EB_PIPELINE_LICENCE_GROUP"], "vasp6");
    assert_eq!(below["env"]["EB_PIPELINE_LINE_STATUS"], "<line-status>");
    assert_eq!(
        below["env"]["EB_PIPELINE_EASYCONFIG"],
        "VASP6-6.5.1-foss-2025a.eb"
    );
    assert!(
        c[3]["env"].get("EB_PIPELINE_LICENCE_GROUP").is_none(),
        "6.6.1 is at the threshold"
    );
}

#[test]
fn with_gids_eb_pipeline_plans_its_own_licence_step() {
    let site = format!(
        "{MINIMAL}\n[licences]\nexempt = [\"ANSYS\"]\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.gids]\nvasp6 = 4242\n[licences.below_version]\nVASP6 = \"6.6.0\"\n[licences.required]\nsoftware = [\"VASP6\", \"ANSYS\"]\n"
    );
    let v = plan_of(
        &site,
        "VASP6-6.5.1-foss-2025a.eb --installpath-software=/x\nFoo-1.0-foss-2025a.eb\n",
        "other",
    );
    let c = &phase(&v, "build")["commands"];
    assert_eq!(c[1]["name"], "licence-apply:VASP6-6.5.1-foss-2025a");
    let a = argv_of(&c[1]);
    let at = a.iter().position(|w| w == "licence-apply").unwrap();
    assert_eq!(a[at - 1], "exec");
    for want in [
        "--easyconfig=VASP6-6.5.1-foss-2025a.eb",
        "--robot-paths-from-eb",
        "--status=<line-status>",
        "--line-option=--installpath-software=/x",
        "--stem=VASP6-6.5.1-foss-2025a",
        "--licensed=ANSYS",
        "--licensed=VASP6",
        "--group=VASP6=vasp6:4242",
        "--below=VASP6=6.6.0",
    ] {
        assert!(a.iter().any(|w| w == want), "{want} not in {a:?}");
    }
    assert_eq!(c.as_array().unwrap().len(), 3, "Foo is not licensed");

    let errs = |extra: &str| {
        site::validate(
            &site::parse(&format!("{MINIMAL}\n[licences]\n{extra}")).unwrap(),
            None,
        )
    };
    assert!(
        errs("[licences.groups]\nVASP6 = \"vasp6\"\n[licences.gids]\nother = 1\n")
            .contains(&"licences.gids: no id for group `vasp6` of `VASP6`".to_string())
    );
    assert!(errs(
        "apply = \"/x\"\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.gids]\nvasp6 = 1\n"
    )
    .contains(&"licences.gids: set gids or apply, not both".to_string()));
}

#[test]
fn an_empty_licence_apply_is_refused() {
    let text =
        format!("{MINIMAL}\n[licences]\napply = \"  \"\n[licences.groups]\nVASP6 = \"vasp6\"\n");
    let s = site::parse(&text).unwrap();
    let errs = site::validate(&s, None);
    assert!(
        errs.iter().any(|e| e.starts_with("licences.apply")),
        "{errs:?}"
    );
}

#[test]
fn admission_runs_no_shell_command_line() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    let text = std::fs::read_to_string(example("eessi-site.toml")).unwrap();
    for (from, to, want) in [
        (
            "quota_gpfs = \"scratch1\"\n",
            "quota_cmd = \"/opt/q\"\n",
            "admission.quota_cmd: removed in 0.11.0",
        ),
        (
            "live_jobs_user = \"build-user\"\n",
            "live_jobs_user = \"build-user\"\nlive_jobs_cmd = \"squeue\"\n",
            "admission.live_jobs_cmd: removed in 0.11.0",
        ),
        (
            "quota_gpfs = \"scratch1\"\n",
            "quota_gpfs = \"scratch1\"\nquota_json = \"/q.json\"\n",
            "two quota sources",
        ),
        ("quota_user = \"build-user\"\n", "", "admission.quota_user"),
        (
            "live_jobs_user = \"build-user\"\n",
            "live_jobs_skip = [\"probe_\"]\n",
            "only read with live_jobs_user",
        ),
        (
            "mmlsquota = \"/opt/storage-scale/bin/mmlsquota\"\n",
            "",
            "admission.mmlsquota",
        ),
        (
            "mmlsquota = \"/opt/storage-scale/bin/mmlsquota\"\n",
            "mmlsquota = \"mmlsquota\"\n",
            "no program is looked up on PATH",
        ),
        (
            "squeue = \"/opt/slurm/bin/squeue\"\n",
            "",
            "needs scheduler.squeue",
        ),
    ] {
        let site = text.replacen(from, to, 1);
        assert_ne!(site, text, "{from}");
        std::fs::write(&path, site).unwrap();
        let o = bin().args(["check", "--site"]).arg(&path).output().unwrap();
        let err = String::from_utf8(o.stderr).unwrap();
        assert_eq!(o.status.code(), Some(2), "{want}: {err}");
        assert!(err.contains(want), "{want}: {err}");
    }
}

#[test]
fn admit_reads_the_gpfs_quota_and_the_live_jobs_as_programs() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("site.toml");
    let text = std::fs::read_to_string(example("eessi-site.toml"))
        .unwrap()
        .replacen(
            "live_jobs_user = \"build-user\"\n",
            "live_jobs_user = \"build-user\"\nlive_jobs_skip = [\"probe_\", \"check-\"]\n",
            1,
        );
    std::fs::write(&path, &text).unwrap();
    let o = bin()
        .args(["explain", "--site"])
        .arg(&path)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let list = d.path().join("l.txt");
    std::fs::write(&list, "Foo-1.0.eb\n").unwrap();
    let target = String::from_utf8(
        bin()
            .args(["targets", "--site"])
            .arg(&path)
            .output()
            .unwrap()
            .stdout,
    )
    .unwrap();
    let target = target.lines().next().unwrap().to_string();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&path)
        .arg("--list")
        .arg(&list)
        .args(["--target", &target, "--build-type", "production"])
        .output()
        .unwrap();
    let out = String::from_utf8_lossy(&o.stdout).into_owned() + &String::from_utf8_lossy(&o.stderr);
    for want in [
        "--quota-gpfs",
        "scratch1",
        "--quota-user",
        "--live-jobs-user",
        "--live-jobs-skip",
        "probe_",
        "check-",
        "--squeue",
        "/opt/slurm/bin/squeue",
        "--mmlsquota",
        "/opt/storage-scale/bin/mmlsquota",
    ] {
        assert!(out.contains(want), "{want}: {out}");
    }
    assert!(
        !out.contains("--quota-cmd") && !out.contains("--live-jobs-cmd"),
        "{out}"
    );
}

/// `[[modules.env]]` for the cache step: one entry, its parts.
const MODULE_ENV: &str = "\n[[modules.env]]\nmodule = \"OpenMPI/*\"\nreason = \"HPCV-3479: Slurm defaults to pmi2\"\n[modules.env.set]\nSLURM_MPI_TYPE = \"pmix\"\n";

#[test]
fn module_env_reaches_the_cache_step_as_json() {
    let site = format!(
        "{MINIMAL}\n[caches]\nfinalize = [\"/usr/bin/python3\"]\ninit_module = \"m\"\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\nconfig_sha256 = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n{MODULE_ENV}"
    );
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    let env = &phase(&v, "caches")["commands"][0]["env"];
    let table: serde_json::Value =
        serde_json::from_str(env["EB_PIPELINE_CACHE_MODULE_ENV"].as_str().unwrap()).unwrap();
    assert_eq!(table[0]["module"], "OpenMPI/*");
    assert_eq!(table[0]["set"]["SLURM_MPI_TYPE"], "pmix");
    assert!(table[0]["provider"].is_null());
    // no table: nothing exported
    let site = site.replace(MODULE_ENV, "");
    let v = plan_of(&site, "Foo-1.0.eb\n", "cpu");
    assert!(phase(&v, "caches")["commands"][0]["env"]
        .get("EB_PIPELINE_CACHE_MODULE_ENV")
        .is_none());
}

#[test]
fn module_env_entries_are_checked() {
    let errs = |text: &str| site::validate(&site::parse(text).unwrap(), None);
    let good = format!("{MINIMAL}{MODULE_ENV}");
    assert!(errs(&good).is_empty(), "{:?}", errs(&good));
    for (from, to, want) in [
        (
            "module = \"OpenMPI/*\"",
            "module = \"OpenMPI\"",
            "is not a `Name/version` glob",
        ),
        (
            "module = \"OpenMPI/*\"",
            "module = \"Open MPI/*\"",
            "is not a `Name/version` glob",
        ),
        (
            "reason = \"HPCV-3479: Slurm defaults to pmi2\"",
            "reason = \" \"",
            "give one line",
        ),
        (
            "SLURM_MPI_TYPE = \"pmix\"",
            "SLURM_MPI_TYPE = \"pm\\\"ix\"",
            "has a quote",
        ),
        (
            "SLURM_MPI_TYPE = \"pmix\"",
            "SLURM_MPI_TYPE = \"pm\\\\ix\"",
            "a backslash",
        ),
        (
            "SLURM_MPI_TYPE = \"pmix\"",
            "SLURM_MPI_TYPE = \"pm\\nix\"",
            "control character",
        ),
        (
            "SLURM_MPI_TYPE = \"pmix\"",
            "9BAD = \"pmix\"",
            "is not an environment variable name",
        ),
        ("SLURM_MPI_TYPE = \"pmix\"\n", "", "names no variable"),
    ] {
        let bad = good.replace(from, to);
        assert_ne!(bad, good, "{want}: the case changed nothing");
        let e = errs(&bad);
        assert!(e.iter().any(|m| m.contains(want)), "{want}: {e:?}");
    }
    let bad = good.replace(
        "module = \"OpenMPI/*\"",
        "module = \"OpenMPI/*\"\nprovider = \"no key\"",
    );
    assert!(errs(&bad)
        .iter()
        .any(|m| m.contains("is not a provider key")));
}

#[test]
fn read_units_parses_and_validates_prelude_waves() {
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(
        sp.join("cpu-prerequisites.list"),
        "Alpha-1.0.eb\nBeta-1.0.eb\nGamma-1.0.eb\nDelta-1.0.eb\n",
    )
    .unwrap();
    std::fs::write(sp.join("shard-01.list"), "App-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "inode_footprint": 40,
                "waves": [
                    {"index": 0, "line_indices": [0, 2], "modules": ["Alpha/1.0", "Gamma/1.0"], "weight": 2},
                    {"index": 1, "line_indices": [1, 3], "modules": ["Beta/1.0", "Delta/1.0"], "weight": 2}
                ]
            },
            "prelude": {"file": null},
            "shards": [{"name": "shard-01", "file": "shard-01.list", "inode_footprint": 10}]
        }"#,
    )
    .unwrap();
    let units = eb_pipeline::plan::read_units(&sp).unwrap();
    assert_eq!(units.len(), 2);
    assert_eq!(units[0].name, "cpu-prerequisites");
    assert_eq!(units[0].waves, vec![vec![0, 2], vec![1, 3]]);
    assert!(units[1].waves.is_empty());

    // Malformed waves (duplicate index / incomplete coverage) must be rejected.
    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "waves": [{"index": 0, "line_indices": [0, 0]}]
            },
            "shards": []
        }"#,
    )
    .unwrap();
    let err = eb_pipeline::plan::read_units(&sp).unwrap_err();
    assert!(err.msg.contains("duplicate line index"), "{}", err.msg);

    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "waves": [{"index": 0, "line_indices": [0, 1]}]
            },
            "shards": []
        }"#,
    )
    .unwrap();
    let err = eb_pipeline::plan::read_units(&sp).unwrap_err();
    assert!(err.msg.contains("covers 2 of 4"), "{}", err.msg);
}

#[test]
fn plan_groups_prelude_waves_according_to_prelude_batching_mode() {
    let d = tempfile::tempdir().unwrap();
    let sp = d.path().join("sp");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(
        sp.join("cpu-prerequisites.list"),
        "Alpha-1.0.eb\nBeta-1.0.eb\nGamma-1.0.eb\nDelta-1.0.eb\n",
    )
    .unwrap();
    std::fs::write(sp.join("shard-01.list"), "App1-1.0.eb\nApp2-1.0.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "waves": [
                    {"index": 0, "line_indices": [0, 1, 2], "modules": ["Alpha/1.0", "Beta/1.0", "Gamma/1.0"]},
                    {"index": 1, "line_indices": [3], "modules": ["Delta/1.0"]}
                ]
            },
            "shards": [{"name": "shard-01", "file": "shard-01.list"}]
        }"#,
    )
    .unwrap();
    let l = d.path().join("l.txt");
    std::fs::write(&l, "App1-1.0.eb\nApp2-1.0.eb\n").unwrap();

    let run_plan = |extra_shards: &str| -> Vec<serde_json::Value> {
        let mut toml = cpu_shard_site("");
        if !extra_shards.is_empty() {
            toml = toml.replace("[shards]", &format!("[shards]\n{extra_shards}"));
        }
        let s = d.path().join("site.toml");
        std::fs::write(&s, toml).unwrap();
        let o = bin()
            .args(["plan", "--site"])
            .arg(&s)
            .arg("--list")
            .arg(&l)
            .args([
                "--target",
                "other",
                "--build-type",
                "production",
                "--shard-plan",
            ])
            .arg(&sp)
            .output()
            .unwrap();
        assert_eq!(
            o.status.code(),
            Some(0),
            "{}",
            String::from_utf8_lossy(&o.stderr)
        );
        let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
        phase(&v, "build")["commands"].as_array().unwrap().clone()
    };

    // Default ("waves"): Wave 0 (3 independent lines) -> 1 grouped batch cmd;
    // Wave 1 (1 line) -> 1 single-line build cmd; shard-01 -> 2 single-line cmds.
    let waves_cmds = run_plan("");
    let names: Vec<&str> = waves_cmds
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        vec![
            "build-batch:cpu-prerequisites:0",
            "build:Delta-1.0",
            "build:App1-1.0",
            "build:App2-1.0",
        ]
    );

    // "unit": All 4 lines of cpu-prerequisites in ONE allocation with --barrier!
    let unit_cmds = run_plan("prelude_batching = \"unit\"\nprelude_concurrency = 2");
    let unit_names: Vec<&str> = unit_cmds
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        unit_names,
        vec![
            "build-batch:cpu-prerequisites:0",
            "build:App1-1.0",
            "build:App2-1.0",
        ]
    );
    let batch_argv = argv_of(&unit_cmds[0]);
    assert!(
        batch_argv.contains(&"run-batch".to_string()) && batch_argv.contains(&"--spec".to_string()),
        "unit mode must invoke typed run-batch subcommand: {batch_argv:?}"
    );
    assert!(
        unit_cmds[0]["note"]
            .as_str()
            .unwrap()
            .contains("2 wave(s) (concurrency 2)"),
        "{}",
        unit_cmds[0]["note"]
    );

    // "waves" with prelude_max_batch = 2 splits the 3-line Wave 0 into [2, 1].
    let capped_cmds = run_plan("prelude_batching = \"waves\"\nprelude_max_batch = 2");
    let capped_names: Vec<&str> = capped_cmds
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        capped_names,
        vec![
            "build-batch:cpu-prerequisites:0",
            "build:Gamma-1.0",
            "build:Delta-1.0",
            "build:App1-1.0",
            "build:App2-1.0",
        ]
    );

    // A target whose build goes through its command route never groups:
    // the route takes one `eb` line per launch, not a run-batch allocation.
    let routed_site = ROUTE.replace(
        "[targets.route.env]",
        "phases = [\"build\"]\n[targets.route.env]",
    );
    let s = d.path().join("site.toml");
    std::fs::write(&s, cpu_shard_site(&routed_site)).unwrap();
    let o = bin()
        .args(["plan", "--site"])
        .arg(&s)
        .arg("--list")
        .arg(&l)
        .args([
            "--target",
            "other",
            "--build-type",
            "production",
            "--shard-plan",
        ])
        .arg(&sp)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    let routed_cmds = phase(&v, "build")["commands"].as_array().unwrap().clone();
    let routed_names: Vec<&str> = routed_cmds
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        routed_names,
        vec![
            "build:Alpha-1.0",
            "build:Beta-1.0",
            "build:Gamma-1.0",
            "build:Delta-1.0",
            "build:App1-1.0",
            "build:App2-1.0",
        ]
    );
    assert!(
        routed_cmds
            .iter()
            .all(|c| !argv_of(c).contains(&"run-batch".to_string())),
        "a routed unit must not launch run-batch"
    );

    // "line": Legacy one allocation per line.
    let line_cmds = run_plan("prelude_batching = \"line\"");
    let line_names: Vec<&str> = line_cmds
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        line_names,
        vec![
            "build:Alpha-1.0",
            "build:Beta-1.0",
            "build:Gamma-1.0",
            "build:Delta-1.0",
            "build:App1-1.0",
            "build:App2-1.0",
        ]
    );
}

//! `eb-junit` turns `eb-pipeline run --result` files into a JUnit report.
#![allow(clippy::disallowed_methods)]

mod common;

use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn bin() -> Command {
    let mut command = common::bin_cmd("eb-junit", env!("CARGO_BIN_EXE_eb-junit"));
    command.env_remove("EB_PIPELINE_RESULT");
    command
}

fn result(exit_code: i32, lines: &str) -> String {
    format!(
        r#"{{
  "schema_version": 1,
  "kind": "result",
  "site": "example",
  "target": "cpu",
  "build_type": "production",
  "run_id": "nightly",
  "exit_code": {exit_code},
  "lines": [{lines}]
}}
"#
    )
}

#[test]
fn help_and_version_exit_zero() {
    let help = bin().arg("--help").output().unwrap();
    assert_eq!(help.status.code(), Some(0));
    let text = String::from_utf8(help.stdout).unwrap();
    assert!(text.contains("eb-junit [--result FILE]... [--reframe-report FILE]... [--out FILE]"));
    assert!(text.contains("--reframe-report FILE"));
    assert!(text.contains("--property NAME=VALUE"));
    assert!(text.contains("--fail-on-failure"));
    assert!(text.contains("Exit 0 means the report was"));
    assert!(help.stderr.is_empty());

    let version = bin().arg("--version").output().unwrap();
    assert_eq!(version.status.code(), Some(0));
    let text = String::from_utf8(version.stdout).unwrap();
    assert!(text.starts_with("eb-junit "), "{text}");
}

fn assert_invalid_json(
    output: &std::process::Output,
    producer: &str,
    path: &std::path::Path,
    empty_stdout: bool,
) {
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    if empty_stdout {
        assert_eq!(output.stdout, b"");
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    let shown = path.display().to_string();
    assert!(
        stderr.contains(producer) && stderr.contains(&shown) && stderr.contains("invalid JSON"),
        "{stderr}"
    );
}

fn junit_malformed() {
    let dir = tempfile::tempdir().unwrap();
    for (flag, name, producer) in [
        ("--result", "result.json", "eb-pipeline run"),
        ("--reframe-report", "reframe.json", "ReFrame"),
    ] {
        let path = dir.path().join(name);
        std::fs::write(&path, "{").unwrap();
        let output = bin().arg(flag).arg(&path).output().unwrap();
        assert_invalid_json(&output, producer, &path, true);
    }
}

fn shard_weights_malformed() {
    for (flag, name) in [("--result", "result.json"), ("--summary", "summary.json")] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(name);
        std::fs::write(&path, "{").unwrap();
        let output = common::bin_cmd("eb-shard-weights", env!("CARGO_BIN_EXE_eb-shard-weights"))
            .arg(flag)
            .arg(&path)
            .env_remove("EB_PIPELINE_RESULT")
            .env_remove("EB_PIPELINE_TARGET")
            .output()
            .unwrap();
        assert_invalid_json(&output, "eb-pipeline run", &path, true);
    }
}

fn metrics_malformed() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    std::fs::write(&path, "{").unwrap();
    let output = common::bin_cmd("eb-pipeline", env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["metrics", "--result"])
        .arg(&path)
        .output()
        .unwrap();
    assert_invalid_json(&output, "eb-pipeline run", &path, false);
}

fn package_plan_malformed() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().display().to_string();
    let bundle = root.path().join("bundle");
    std::fs::create_dir_all(&bundle).unwrap();
    let manifest = bundle.join("package.plan.json");
    std::fs::write(&manifest, "{").unwrap();
    let site = root.path().join("site.toml");
    std::fs::write(
        &site,
        format!(
            "\
schema_version = 1
kind = \"site\"
[site]
name = \"t\"
[scheduler]
kind = \"local\"
[[targets]]
name = \"cpu\"
[filesystems]
scratch = \"{root_path}/scratch\"
tmp = \"{root_path}/tmp\"
build_path = \"{root_path}/build\"
install_root = \"{root_path}/install\"
log_root = \"{root_path}/logs\"
[modules]
init = []
"
        ),
    )
    .unwrap();
    let output = common::bin_cmd("eb-pipeline", env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["plan", "--site"])
        .arg(&site)
        .args(["--package-plan"])
        .arg(&bundle)
        .args([
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "package-plan",
            "--log-stamp",
            "20261117_120000",
        ])
        .output()
        .unwrap();
    assert_invalid_json(&output, "eb-stack package plan", &manifest, false);
}

fn attest_verify_malformed() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().display().to_string();
    std::fs::create_dir_all(root.path().join("easyconfigs")).unwrap();
    std::fs::write(root.path().join("key.pem"), "k\n").unwrap();
    let site = root.path().join("site.toml");
    std::fs::write(
        &site,
        format!(
            "\
schema_version = 1
kind = \"site\"
[site]
name = \"t\"
[scheduler]
kind = \"local\"
[[targets]]
name = \"cpu\"
[filesystems]
scratch = \"{root_path}/scratch\"
tmp = \"{root_path}/tmp\"
build_path = \"{root_path}/build\"
install_root = \"{root_path}/install\"
log_root = \"{root_path}/logs\"
[modules]
init = []

[attest]
enabled = true
log_dir = \"{root_path}/log\"
key = \"{root_path}/key.pem\"
origin = \"example.org/inputs\"
trusted = [\"example.org/inputs+abcd+AAAA\"]
easyconfigs = [\"{root_path}/easyconfigs\"]
"
        ),
    )
    .unwrap();
    let list = root.path().join("list.txt");
    std::fs::write(&list, "Foo-1.0.eb\n").unwrap();
    let from = root.path().join("plan.json");
    std::fs::write(&from, "{").unwrap();
    let output = common::bin_cmd("eb-pipeline", env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["verify", "--site"])
        .arg(&site)
        .args(["--list"])
        .arg(&list)
        .args(["--target", "cpu", "--build-type", "production", "--from"])
        .arg(&from)
        .output()
        .unwrap();
    assert_invalid_json(&output, "eb-pipeline plan or run", &from, false);
}

#[test]
fn malformed_inputs_name_their_producers_and_paths() {
    for row in [
        junit_malformed as fn(),
        shard_weights_malformed,
        metrics_malformed,
        package_plan_malformed,
        attest_verify_malformed,
    ] {
        row();
    }
}

#[test]
fn special_report_inputs_are_refused_promptly() {
    let dir = tempfile::tempdir().unwrap();
    let named_pipe = dir.path().join("input.pipe");
    let raw = CString::new(named_pipe.as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(raw.as_ptr(), 0o600) }, 0);
    for flag in ["--result", "--reframe-report"] {
        let mut child = bin()
            .arg(flag)
            .arg(&named_pipe)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while child.try_wait().unwrap().is_none() {
            if Instant::now() >= deadline {
                child.kill().unwrap();
                child.wait().unwrap();
                panic!("eb-junit {flag} blocked on a named pipe");
            }
            std::thread::yield_now();
        }
        let output = child.wait_with_output().unwrap();

        assert_eq!(output.status.code(), Some(2));
        assert_eq!(output.stdout, b"");
        assert_eq!(
            String::from_utf8_lossy(&output.stderr),
            format!(
                "eb-junit: cannot read {}: not a regular file\n",
                named_pipe.display()
            )
        );
    }
}

#[test]
fn default_stdout_and_status_remain_byte_for_byte_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    std::fs::write(&path, result(0, "")).unwrap();
    let output = bin().arg("--result").arg(&path).output().unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(output.stderr, b"");
    assert_eq!(
        output.stdout,
        concat!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
            "<testsuites name=\"eb-pipeline\" tests=\"0\" failures=\"0\" errors=\"0\" skipped=\"0\" time=\"0.000\">\n",
            "  <testsuite name=\"example/cpu\" tests=\"0\" failures=\"0\" errors=\"0\" skipped=\"0\" time=\"0.000\" hostname=\"cpu\">\n",
            "    <properties>\n",
            "      <property name=\"schema_version\" value=\"1\"/>\n",
            "      <property name=\"site\" value=\"example\"/>\n",
            "      <property name=\"target\" value=\"cpu\"/>\n",
            "      <property name=\"build_type\" value=\"production\"/>\n",
            "      <property name=\"run_id\" value=\"nightly\"/>\n",
            "      <property name=\"exit_code\" value=\"0\"/>\n",
            "    </properties>\n",
            "  </testsuite>\n",
            "</testsuites>\n",
        )
        .as_bytes()
    );
    let gated = bin()
        .arg("--result")
        .arg(&path)
        .arg("--fail-on-failure")
        .output()
        .unwrap();
    assert_eq!(gated.status.code(), Some(0));
    assert_eq!(gated.stdout, output.stdout);
    assert!(gated.stderr.is_empty());
}

#[test]
fn result_environment_falls_back_and_the_flag_wins() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    std::fs::write(&path, result(0, "")).unwrap();
    let from_env = bin().env("EB_PIPELINE_RESULT", &path).output().unwrap();
    let from_flag = bin()
        .args(["--result"])
        .arg(&path)
        .env("EB_PIPELINE_RESULT", dir.path().join("wrong.json"))
        .output()
        .unwrap();
    assert_eq!(from_env.status.code(), Some(0));
    assert_eq!(from_flag.status.code(), Some(0));
    assert_eq!(from_env.stdout, from_flag.stdout);
    assert!(from_env.stderr.is_empty());
    assert!(from_flag.stderr.is_empty());
}

#[test]
fn default_reframe_output_and_status_remain_byte_for_byte_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("reframe.json"),
        r#"{
  "report_version": "4.8",
  "runs": [
    {
      "system": "cluster",
      "partition": "cpu",
      "environ": "foss",
      "testcases": []
    }
  ]
}"#,
    )
    .unwrap();
    let output = bin()
        .current_dir(dir.path())
        .args(["--reframe-report", "reframe.json"])
        .env("EB_PIPELINE_RESULT", "wrong.json")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(output.stderr, b"");
    assert_eq!(
        output.stdout,
        concat!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
            "<testsuites name=\"eb-pipeline\" tests=\"0\" failures=\"0\" errors=\"0\" skipped=\"0\" time=\"0.000\">\n",
            "  <testsuite name=\"reframe/cluster/cpu/foss\" tests=\"0\" failures=\"0\" errors=\"0\" skipped=\"0\" time=\"0.000\" hostname=\"cpu\">\n",
            "    <properties>\n",
            "      <property name=\"source\" value=\"reframe-report\"/>\n",
            "      <property name=\"report\" value=\"reframe.json\"/>\n",
            "      <property name=\"run_index\" value=\"1\"/>\n",
            "      <property name=\"system\" value=\"cluster\"/>\n",
            "      <property name=\"partition\" value=\"cpu\"/>\n",
            "      <property name=\"environ\" value=\"foss\"/>\n",
            "      <property name=\"report_version\" value=\"4.8\"/>\n",
            "    </properties>\n",
            "  </testsuite>\n",
            "</testsuites>\n",
        )
        .as_bytes()
    );
}

#[test]
fn output_aliases_are_refused_before_report_inputs_are_changed() {
    let dir = tempfile::tempdir().unwrap();
    let result_path = dir.path().join("result.json");
    let result_bytes = result(0, "");
    std::fs::write(&result_path, &result_bytes).unwrap();
    let result_alias = dir.path().join("result.xml");
    std::os::unix::fs::symlink(&result_path, &result_alias).unwrap();

    let output = bin()
        .arg("--result")
        .arg(&result_path)
        .arg("--out")
        .arg(&result_alias)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, b"");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("--result and --out must name different files"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(std::fs::read_to_string(&result_path).unwrap(), result_bytes);

    let reframe_path = dir.path().join("reframe.json");
    let reframe_bytes = r#"{"runs":[]}"#;
    std::fs::write(&reframe_path, reframe_bytes).unwrap();
    let reframe_alias = dir.path().join("reframe.xml");
    std::fs::hard_link(&reframe_path, &reframe_alias).unwrap();
    let output = bin()
        .arg("--reframe-report")
        .arg(&reframe_path)
        .arg("--out")
        .arg(&reframe_alias)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, b"");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("--reframe-report and --out must name different files"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        std::fs::read_to_string(&reframe_path).unwrap(),
        reframe_bytes
    );
}

#[test]
fn custom_properties_apply_to_every_suite() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("result.json"), result(0, "")).unwrap();
    std::fs::write(
        dir.path().join("reframe.json"),
        r#"{"runs":[{"system":"cluster","partition":"cpu","environ":"foss","testcases":[]}]}"#,
    )
    .unwrap();
    let output = bin()
        .current_dir(dir.path())
        .args([
            "--result",
            "result.json",
            "--reframe-report",
            "reframe.json",
            "--property",
            "pipeline=first",
            "--property",
            "site=nightly & smoke",
            "--property=pipeline=42",
            "--property",
            "empty=",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(output.stderr.is_empty());
    let xml = String::from_utf8(output.stdout).unwrap();
    assert_eq!(
        xml.matches("<property name=\"pipeline\" value=\"42\"/>")
            .count(),
        2,
        "{xml}"
    );
    assert_eq!(
        xml.matches("<property name=\"site\" value=\"nightly &amp; smoke\"/>")
            .count(),
        2,
        "{xml}"
    );
    assert_eq!(
        xml.matches("<property name=\"empty\" value=\"\"/>").count(),
        2,
        "{xml}"
    );
    assert!(!xml.contains("value=\"first\""), "{xml}");
    assert!(!xml.contains("value=\"example\""), "{xml}");
}

#[test]
fn a_property_requires_a_name_and_value_separator() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    std::fs::write(&path, result(0, "")).unwrap();
    let output = bin()
        .arg("--result")
        .arg(&path)
        .args(["--property", "pipeline"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(output.stderr, b"eb-junit: --property expects NAME=VALUE\n");
}

#[test]
fn a_result_file_is_reported_and_left_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    let raw = result(
        1,
        r#"{"easyconfig":"Ok-1.0.eb","unit":"all","phase":"build","status":"success","log":"logs/ok.log","duration_seconds":0.5},
           {"easyconfig":"Bad.eb","unit":"all","phase":"build","status":"failed","exit_code":1,"log":"logs/bad.log"}"#,
    );
    std::fs::write(&path, &raw).unwrap();
    let out = dir.path().join("junit.xml");
    std::fs::write(&out, b"complete old report\n").unwrap();
    let old_inode = std::fs::metadata(&out).unwrap().ino();
    let o = bin()
        .arg("--result")
        .arg(&path)
        .arg("--out")
        .arg(&out)
        .output()
        .unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    assert!(o.stdout.is_empty());
    assert!(o.stderr.is_empty());
    assert_ne!(std::fs::metadata(&out).unwrap().ino(), old_inode);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), raw);
    let xml = std::fs::read_to_string(&out).unwrap();
    assert!(xml.contains("tests=\"2\" failures=\"1\" errors=\"0\" skipped=\"0\""));
    assert!(xml.contains(
        "<testcase name=\"cpu/Ok-1.0.eb\" classname=\"example/cpu\" file=\"Ok-1.0.eb\" time=\"0.500\"/>"
    ));
    assert!(!xml.contains("logs/ok.log"), "{xml}");
    assert!(xml.contains("<failure type=\"failed\" message=\"failed\">"));
    assert!(xml.contains("log: logs/bad.log"));
}

#[test]
fn fail_on_failure_writes_the_same_report_before_returning_one() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("result.json");
    std::fs::write(
        &path,
        result(
            1,
            r#"{"easyconfig":"Bad.eb","unit":"all","phase":"build","status":"failed","exit_code":1}"#,
        ),
    )
    .unwrap();

    let default = bin().arg("--result").arg(&path).output().unwrap();
    assert_eq!(default.status.code(), Some(0));
    assert!(default.stderr.is_empty());

    let gated = bin()
        .arg("--result")
        .arg(&path)
        .arg("--fail-on-failure")
        .output()
        .unwrap();
    assert_eq!(gated.status.code(), Some(1));
    assert_eq!(gated.stdout, default.stdout);
    assert!(gated.stderr.is_empty());

    let report = dir.path().join("junit.xml");
    let gated_file = bin()
        .arg("--result")
        .arg(&path)
        .arg("--out")
        .arg(&report)
        .arg("--fail-on-failure")
        .output()
        .unwrap();
    assert_eq!(gated_file.status.code(), Some(1));
    assert!(gated_file.stdout.is_empty());
    assert!(gated_file.stderr.is_empty());
    assert_eq!(std::fs::read(report).unwrap(), default.stdout);
}

#[test]
fn a_plan_and_a_missing_file_are_usage_errors() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("plan.json");
    std::fs::write(&path, "{\"kind\":\"plan\"}\n").unwrap();
    let o = bin().arg("--result").arg(&path).output().unwrap();
    assert_eq!(o.status.code(), Some(2));
    assert!(o.stdout.is_empty());
    let err = String::from_utf8(o.stderr).unwrap();
    assert!(err.starts_with("eb-junit: "), "{err}");
    assert!(
        err.contains("expected kind `result`, found `plan`"),
        "{err}"
    );

    let missing = dir.path().join("missing.json");
    let o = bin().arg("--result").arg(&missing).output().unwrap();
    assert_eq!(o.status.code(), Some(2));
    let err = String::from_utf8(o.stderr).unwrap();
    assert!(err.contains("cannot read"), "{err}");
}

#[test]
fn a_reframe_report_adds_suites() {
    let dir = tempfile::tempdir().unwrap();
    let report = dir.path().join("reframe.json");
    std::fs::write(
        &report,
        r#"{
  "report_version": "4.8",
  "runs": [
    {
      "system": "cluster",
      "partition": "cpu",
      "environ": "foss",
      "testcases": [
        {"name": "checks/ok", "result": "success", "time_total": 0.5},
        {"name": "checks/wait", "result": "skipped", "fail_reason": "maint"},
        {"name": "checks/fail", "result": "failure", "fail_reason": "wrong answer"}
      ]
    }
  ]
}"#,
    )
    .unwrap();
    let o = bin().arg("--reframe-report").arg(&report).output().unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let xml = String::from_utf8(o.stdout).unwrap();
    assert!(xml.contains("name=\"reframe/cluster/cpu/foss\""), "{xml}");
    assert!(xml.contains("name=\"checks/ok\""), "{xml}");
    assert!(xml.contains("<skipped message=\"skipped\">"), "{xml}");
    assert!(
        xml.contains("<failure type=\"failure\" message=\"failure\">"),
        "{xml}"
    );
    let gated = bin()
        .args(["--reframe-report"])
        .arg(&report)
        .arg("--fail-on-failure")
        .output()
        .unwrap();
    assert_eq!(gated.status.code(), Some(1));
    assert_eq!(gated.stdout, xml.as_bytes());
    assert!(gated.stderr.is_empty());
}

#[test]
fn the_pages_name_eb_junit() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("docs/orgmode");
    for rel in [
        "howto/publish-a-junit-report.org",
        "reference/junit.org",
        "reference/cli.org",
    ] {
        let page = std::fs::read_to_string(root.join(rel)).unwrap();
        assert!(page.contains("eb-junit"), "{rel}");
        assert!(page.contains("--reframe-report"), "{rel}");
        assert!(page.contains("--property"), "{rel}");
    }
    let howto = std::fs::read_to_string(root.join("howto/index.org")).unwrap();
    assert!(howto.contains("publish-a-junit-report"), "{howto}");
    let reference = std::fs::read_to_string(root.join("reference/index.org")).unwrap();
    assert!(reference.contains("\n   junit\n"), "{reference}");
}

#[test]
fn value_options_do_not_consume_the_next_long_option() {
    let output = bin()
        .args(["--result", "--fail-on-failure"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, b"");
    assert_eq!(output.stderr, b"eb-junit: --result needs a value\n");
}

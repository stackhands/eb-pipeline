//! `eb-pipeline closure publish` and `closure verify` tests.
#![allow(clippy::disallowed_methods)]

mod common;

use eb_pipeline::site;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

fn bin() -> Command {
    common::bin_cmd("eb-pipeline", env!("CARGO_BIN_EXE_eb-pipeline"))
}

fn write_exec(dir: &Path, name: &str, script: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, script).unwrap();
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&path, perms).unwrap();
    path
}

fn minimal_site_toml(extra: &str) -> String {
    format!(
        r#"schema_version = 1
kind = "site"

[site]
name = "demo-site"
stack_generation = "2026.06"

[scheduler]
kind = "local"

[[targets]]
name = "cpu"

[filesystems]
install_root = "/opt/site"
scratch = "/tmp/scratch"
build_path = "/tmp/build/{{target}}"
tmp = "/tmp/eb"
log_root = "/tmp/logs"
{extra}
"#
    )
}

#[test]
fn closure_section_validation_catches_bad_format_relative_paths_and_partial_ledger() {
    let bad = minimal_site_toml(
        r#"
[closure]
enabled = true
format = "zip"
sign_key = "relative/key"
ledger_log = "/srv/ledger/2026.06.jsonl"
"#,
    );
    let parsed = site::parse(&bad).unwrap();
    let errs = site::validate(&parsed, None);
    assert!(
        errs.iter().any(|e| e.contains("closure.format")),
        "expected closure.format error: {errs:?}"
    );
    assert!(
        errs.iter().any(|e| e.contains("closure.sign_key")),
        "expected closure.sign_key error: {errs:?}"
    );
    assert!(
        errs.iter()
            .any(|e| e.contains("ledger_log, ledger_key and ledger_head")),
        "expected partial ledger error: {errs:?}"
    );

    let good = minimal_site_toml(
        r#"
[closure]
enabled = true
format = "tar.zst"
sign_key = "/etc/site/closure_ed25519"
allowed_signers = "/etc/site/allowed_signers"
ledger_log = "/srv/ledger/2026.06.jsonl"
ledger_key = "/etc/site/ledger.pem"
ledger_head = "/srv/heads/2026.06.json"
ledger_pubkey = "/etc/site/ledger.pub"
"#,
    );
    let parsed = site::parse(&good).unwrap();
    let errs = site::validate(&parsed, None);
    assert!(errs.is_empty(), "unexpected validation errors: {errs:?}");
}

#[test]
fn closure_publish_and_verify_delegate_to_eb_local_and_eb_stack() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let log_dir = root.join("calls");
    std::fs::create_dir_all(&log_dir).unwrap();

    let eb_local_log = log_dir.join("eb-local.args");
    let eb_stack_log = log_dir.join("eb-stack.args");

    let stub_eb_local = write_exec(
        root,
        "stub-eb-local",
        &format!(
            r#"#!/bin/sh
printf '%s\n' "$*" >> "{}"
if [ "$1" = "closure" ] && [ "$2" = "export" ]; then
  out=""
  sign=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      -o|--output) out="$2"; shift 2 ;;
      --sign) sign="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'dummy-archive' > "$out"
  if [ -n "$sign" ]; then
    printf 'dummy-sig' > "$out.sig"
  fi
  printf '{{"schema_version":1,"kind":"closure-export","closure_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","archive_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","source_prefix":"/opt/site","target":"x86_64/amd/zen4","format":"zst","modules":["demo/1.0"]}}\n'
  exit 0
fi
if [ "$1" = "closure" ] && [ "$2" = "verify" ]; then
  printf '{{"schema_version":1,"kind":"closure-verify","ok":true,"sig_verified":true,"ledger_verified":true}}\n'
  exit 0
fi
exit 2
"#,
            eb_local_log.display()
        ),
    );

    let stub_eb_stack = write_exec(
        root,
        "stub-eb-stack",
        &format!(
            r#"#!/bin/sh
printf '%s\n' "$*" >> "{}"
if [ "$1" = "ledger" ] && [ "$2" = "append" ]; then
  printf 'appended record 7 id deadbeef; head size 8 root cafebabe\n'
  exit 0
fi
if [ "$1" = "ledger" ] && [ "$2" = "prove" ]; then
  out=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) out="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '{{"schema_version":1,"kind":"eb-stack-ledger-proof","index":7}}\n' > "$out"
  printf 'wrote inclusion proof for record 7\n'
  exit 0
fi
exit 2
"#,
            eb_stack_log.display()
        ),
    );

    let site_path = root.join("site.toml");
    let sign_key = root.join("closure_ed25519");
    let allowed = root.join("allowed_signers");
    let ledger_log = root.join("ledger.jsonl");
    let ledger_key = root.join("ledger.pem");
    let ledger_head = root.join("head.json");
    let ledger_pub = root.join("ledger.pub");
    for p in [&sign_key, &allowed, &ledger_key, &ledger_pub] {
        std::fs::write(p, "dummy\n").unwrap();
    }

    let site_toml = minimal_site_toml(&format!(
        r#"
[site.tools.eb_local]
bin = "{}"

[site.tools.eb_stack]
bin = "{}"

[closure]
enabled = true
format = "tar.zst"
sign_key = "{}"
allowed_signers = "{}"
ledger_log = "{}"
ledger_key = "{}"
ledger_head = "{}"
ledger_pubkey = "{}"
"#,
        stub_eb_local.display(),
        stub_eb_stack.display(),
        sign_key.display(),
        allowed.display(),
        ledger_log.display(),
        ledger_key.display(),
        ledger_head.display(),
        ledger_pub.display(),
    ));
    std::fs::write(&site_path, site_toml).unwrap();

    let archive = root.join("demo.tar.zst");
    let pub_out = bin()
        .args([
            "closure",
            "publish",
            "--site",
            site_path.to_str().unwrap(),
            "--out",
            archive.to_str().unwrap(),
            "--json",
            "demo/1.0",
        ])
        .output()
        .unwrap();
    assert_eq!(
        pub_out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&pub_out.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&pub_out.stdout).unwrap();
    assert_eq!(receipt["kind"], "pipeline-closure-publish");
    assert_eq!(
        receipt["closure_id"],
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    );
    assert_eq!(receipt["ledger_index"], 7);
    assert!(PathBuf::from(format!("{}.sig", archive.display())).is_file());
    assert!(PathBuf::from(format!("{}.ledger-proof.json", archive.display())).is_file());

    let ver_out = bin()
        .args([
            "closure",
            "verify",
            "--site",
            site_path.to_str().unwrap(),
            "--json",
            archive.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(
        ver_out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&ver_out.stderr)
    );
    let ver_doc: serde_json::Value = serde_json::from_slice(&ver_out.stdout).unwrap();
    assert_eq!(ver_doc["ok"], true);
    assert_eq!(ver_doc["sig_verified"], true);
    assert_eq!(ver_doc["ledger_verified"], true);

    let local_calls = std::fs::read_to_string(&eb_local_log).unwrap();
    assert!(local_calls.contains("--allowed-signers"), "{local_calls}");
    assert!(local_calls.contains("--ledger-proof"), "{local_calls}");
    assert!(local_calls.contains("--ledger-pubkey"), "{local_calls}");
    let stack_calls = std::fs::read_to_string(&eb_stack_log).unwrap();
    assert!(stack_calls.contains("ledger append"), "{stack_calls}");
    assert!(stack_calls.contains("ledger prove"), "{stack_calls}");

    // Fail-closed: stripping detached .sig or .ledger-proof.json while trust
    // roots are configured must be refused without calling eb-local verify.
    let stripped_sig = root.join("no-sig.tar.zst");
    std::fs::write(&stripped_sig, b"dummy").unwrap();
    let res_no_sig = bin()
        .args([
            "closure",
            "verify",
            "--site",
            site_path.to_str().unwrap(),
            stripped_sig.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(res_no_sig.status.code(), Some(eb_pipeline::exit::REFUSED));
    assert!(
        String::from_utf8_lossy(&res_no_sig.stderr).contains("missing while allowed_signers"),
        "stderr: {}",
        String::from_utf8_lossy(&res_no_sig.stderr)
    );

    std::fs::write(format!("{}.sig", stripped_sig.display()), b"dummy-sig").unwrap();
    let res_no_proof = bin()
        .args([
            "closure",
            "verify",
            "--site",
            site_path.to_str().unwrap(),
            stripped_sig.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(res_no_proof.status.code(), Some(eb_pipeline::exit::REFUSED));
    assert!(
        String::from_utf8_lossy(&res_no_proof.stderr).contains("missing while ledger_pubkey"),
        "stderr: {}",
        String::from_utf8_lossy(&res_no_proof.stderr)
    );
}

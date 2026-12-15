//! `install` and `install --verify` with `asset_dir`, which holds the assets,
//! so no test reaches the network.
#![allow(clippy::disallowed_methods)]

use sha2::{Digest, Sha256};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

fn hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn write_exec(path: &Path, text: &str) {
    std::fs::write(path, text).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

struct World {
    dir: tempfile::TempDir,
    site: PathBuf,
}

/// A program that prints `name VERSION` for `--version`.
fn program(version: &str) -> String {
    format!("#!/bin/sh\necho \"tool {version}\"\n")
}

fn world(asset: &[u8], sha: &str, version: &str) -> World {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir(root.join("assets")).unwrap();
    std::fs::write(root.join("assets/tool-asset"), asset).unwrap();
    let site = root.join("site.toml");
    std::fs::write(
        &site,
        format!(
            r#"schema_version = 1
kind = "site"
[site]
name = "t"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{r}/s"
tmp = "{r}/t"
build_path = "{r}/b"
install_root = "{r}/i"
log_root = "{r}/l"
[install]
root = "{r}/libexec"
asset_dir = "{r}/assets"
[[install.tools]]
name = "tool"
version = "{version}"
url = "https://example.invalid/v1/tool-asset"
sha256 = "{sha}"
"#,
            r = root.display()
        ),
    )
    .unwrap();
    World { dir, site }
}

fn ebp(w: &World, args: &[&str]) -> (i32, String) {
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .arg("install")
        .arg("--site")
        .arg(&w.site)
        .args(args)
        .output()
        .unwrap();
    (
        o.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&o.stderr).into_owned(),
    )
}

fn installed(w: &World) -> PathBuf {
    w.dir.path().join("libexec/tool/1.2.3/tool")
}

#[test]
fn installs_a_pinned_program_once_and_verifies_it() {
    let p = program("1.2.3");
    let w = world(p.as_bytes(), &hex(p.as_bytes()), "1.2.3");
    let (code, err) = ebp(&w, &["--verify"]);
    assert_eq!(code, 1, "{err}");
    assert!(err.contains("tool 1.2.3"), "{err}");

    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    assert!(err.contains("installed at"), "{err}");
    let meta = std::fs::metadata(installed(&w)).unwrap();
    assert_eq!(meta.permissions().mode() & 0o777, 0o755);
    assert_eq!(std::fs::read_to_string(installed(&w)).unwrap(), p);

    let (code, err) = ebp(&w, &["--verify"]);
    assert_eq!(code, 0, "{err}");
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    assert!(err.contains("already at"), "{err}");
}

#[test]
fn a_download_without_its_pinned_digest_installs_nothing() {
    let p = program("1.2.3");
    let w = world(p.as_bytes(), &"0".repeat(64), "1.2.3");
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 1, "{err}");
    assert!(err.contains("not the pinned"), "{err}");
    assert!(!installed(&w).exists());
    assert!(!w.dir.path().join("libexec/tool/1.2.3/.tool.new").exists());
}

#[test]
fn a_program_that_reports_another_version_is_not_installed() {
    let p = program("9.9.9");
    let w = world(p.as_bytes(), &hex(p.as_bytes()), "1.2.3");
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 1, "{err}");
    assert!(err.contains("not version 1.2.3"), "{err}");
    assert!(!installed(&w).exists());
    assert!(!w.dir.path().join("libexec/tool/1.2.3/.tool.new").exists());
}

#[test]
fn a_changed_install_is_replaced_and_a_link_is_not_trusted() {
    let p = program("1.2.3");
    let w = world(p.as_bytes(), &hex(p.as_bytes()), "1.2.3");
    std::fs::create_dir_all(installed(&w).parent().unwrap()).unwrap();
    let elsewhere = w.dir.path().join("elsewhere");
    std::fs::write(&elsewhere, &p).unwrap();
    std::os::unix::fs::symlink(&elsewhere, installed(&w)).unwrap();
    let (code, err) = ebp(&w, &["--verify"]);
    assert_eq!(
        code, 1,
        "a link to the right bytes is not an install: {err}"
    );
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    assert!(std::fs::symlink_metadata(installed(&w))
        .unwrap()
        .file_type()
        .is_file());

    write_exec(&installed(&w), "#!/bin/sh\necho tool 1.2.3 changed\n");
    let (code, err) = ebp(&w, &["--verify"]);
    assert_eq!(code, 1, "{err}");
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    assert!(err.contains("installing it again"), "{err}");
    assert_eq!(std::fs::read_to_string(installed(&w)).unwrap(), p);
}

#[test]
fn a_program_is_taken_out_of_a_tar_xz_asset() {
    let p = program("1.2.3");
    let mut tarball = Vec::new();
    {
        let mut b = tar::Builder::new(&mut tarball);
        for (name, body) in [
            ("pkg/README", "not the program\n"),
            ("pkg/tool", p.as_str()),
        ] {
            let mut h = tar::Header::new_gnu();
            h.set_size(body.len() as u64);
            h.set_mode(0o755);
            h.set_cksum();
            b.append_data(&mut h, name, body.as_bytes()).unwrap();
        }
        b.finish().unwrap();
    }
    let mut asset = Vec::new();
    lzma_rs::xz_compress(&mut std::io::Cursor::new(tarball), &mut asset).unwrap();
    let w = world(&asset, &hex(&asset), "1.2.3");
    let text = std::fs::read_to_string(&w.site).unwrap()
        + &format!(
            "member = \"pkg/tool\"\nprogram_sha256 = \"{}\"\n",
            hex(p.as_bytes())
        );
    std::fs::write(&w.site, &text).unwrap();
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    assert_eq!(std::fs::read_to_string(installed(&w)).unwrap(), p);
    let (code, err) = ebp(&w, &["--verify"]);
    assert_eq!(code, 0, "{err}");
    assert!(
        !std::fs::read_dir(w.dir.path().join("libexec"))
            .unwrap()
            .any(|e| e
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".install-work")),
        "the work directory is removed"
    );

    // A member that is not in the archive installs nothing.
    let w = world(&asset, &hex(&asset), "1.2.3");
    let text = std::fs::read_to_string(&w.site).unwrap()
        + &format!(
            "member = \"pkg/other\"\nprogram_sha256 = \"{}\"\n",
            hex(p.as_bytes())
        );
    std::fs::write(&w.site, text).unwrap();
    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 1, "{err}");
    assert!(err.contains("has no pkg/other"), "{err}");
    assert!(!installed(&w).exists());
}

#[test]
fn check_refuses_a_pin_that_is_not_one() {
    let p = program("1.2.3");
    let w = world(p.as_bytes(), "ABC", "1.2.3");
    let text = std::fs::read_to_string(&w.site).unwrap().replace(
        "https://example.invalid/v1/tool-asset",
        "http://example.invalid/v1/tool-asset",
    ) + "member = \"../x\"\n";
    std::fs::write(&w.site, text).unwrap();
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["check", "--site"])
        .arg(&w.site)
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&o.stderr);
    assert_eq!(o.status.code(), Some(2), "{err}");
    for want in [
        "not an https:// URL",
        "sha256: not 64",
        "member and program_sha256 go together",
    ] {
        assert!(err.contains(want), "{want}: {err}");
    }
}

fn run_with_gate(w: &World) -> (i32, String, PathBuf) {
    let list = w.dir.path().join("list");
    std::fs::write(&list, "x-1.0.eb\n").unwrap();
    let result = w.dir.path().join("result.json");
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--dry-run",
            "--verify-install",
            "--site",
        ])
        .arg(&w.site)
        .arg("--list")
        .arg(&list)
        .arg("--result")
        .arg(&result)
        .output()
        .unwrap();
    (
        o.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&o.stderr).into_owned(),
        result,
    )
}

#[test]
fn run_with_verify_install_is_refused_before_it_starts_until_the_pins_hold() {
    let p = program("1.2.3");
    let w = world(p.as_bytes(), &hex(p.as_bytes()), "1.2.3");
    let (code, err, result) = run_with_gate(&w);
    assert_eq!(code, 78, "{err}");
    assert!(
        err.contains("install --verify exited 1; the run is refused"),
        "{err}"
    );
    assert!(!result.exists());

    let (code, err) = ebp(&w, &[]);
    assert_eq!(code, 0, "{err}");
    let (code, err, _) = run_with_gate(&w);
    assert_ne!(code, 78, "{err}");
    assert!(!err.contains("the run is refused"), "{err}");
}

//! `exec force-flags`: forced lines of a build list, their authors, and the
//! reminder sent to each.
#![allow(clippy::disallowed_methods)]

mod common;

use std::path::{Path, PathBuf};
use std::process::Command;

const GIT: &str = "/usr/bin/git";

fn git(dir: &Path, email: &str, args: &[&str]) {
    let out = Command::new(GIT)
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=A", "-c"])
        .arg(format!("user.email={email}"))
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

struct Repo {
    _d: tempfile::TempDir,
    root: PathBuf,
    list: PathBuf,
    mail: PathBuf,
    sendmail: PathBuf,
}

/// A checkout whose list has a forced line committed by `email`, a plain
/// line, and an uncommitted forced line; a sendmail stub that appends its
/// arguments and message to `mail`.
fn repo(email: &str) -> Repo {
    let d = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(d.path()).unwrap();
    let work = root.join("work");
    std::fs::create_dir(&work).unwrap();
    git(&work, email, &["init", "-q"]);
    let list = work.join("Site-2026");
    std::fs::write(&list, "# list\nA-1.eb\nB-1.eb --force\n").unwrap();
    git(&work, email, &["add", "Site-2026"]);
    git(&work, email, &["commit", "-q", "-m", "x"]);
    std::fs::write(&list, "# list\nA-1.eb\nB-1.eb --force\nC-1.eb -f\n").unwrap();
    let mail = root.join("mail");
    let sendmail = root.join("sendmail");
    common::write_exec(
        &sendmail,
        &format!(
            "#!/bin/sh\nprintf 'ARGV %s\\n' \"$*\" >> {m}\ncat >> {m}\n",
            m = mail.display()
        ),
    );
    Repo {
        _d: d,
        root,
        list,
        mail,
        sendmail,
    }
}

fn run(r: &Repo, sendmail: bool) -> (i32, String) {
    let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
    c.args(["exec", "force-flags", "--git", GIT, "--repo"])
        .arg(r.list.parent().unwrap());
    if sendmail {
        c.arg("--sendmail").arg(&r.sendmail);
    }
    let out = c.arg(&r.list).output().unwrap();
    (
        out.status.code().unwrap(),
        String::from_utf8_lossy(&out.stdout).into_owned(),
    )
}

#[test]
fn a_committed_forced_line_reminds_its_author_and_an_uncommitted_one_does_not() {
    let r = repo("a.b@example.org");
    let (rc, out) = run(&r, true);
    assert_eq!(rc, 0, "{out}");
    assert!(out.contains("Site-2026:3: B-1.eb --force"), "{out}");
    assert!(out.contains("by a.b@example.org"), "{out}");
    assert!(out.contains("reminder sent"), "{out}");
    assert!(out.contains("Site-2026:4: C-1.eb -f"), "{out}");
    assert!(out.contains("not committed yet: no reminder"), "{out}");
    let mail = std::fs::read_to_string(&r.mail).unwrap();
    assert_eq!(mail.matches("ARGV ").count(), 1, "{mail}");
    assert!(mail.starts_with("ARGV -oi -- a.b@example.org\n"), "{mail}");
    assert!(mail.contains("To: a.b@example.org\nSubject: Jenkins, warning\n"));
    assert!(mail.contains("Line:   B-1.eb --force\n"), "{mail}");
}

#[test]
fn without_sendmail_the_lines_are_named_and_nothing_is_sent() {
    let r = repo("a.b@example.org");
    let (rc, out) = run(&r, false);
    assert_eq!(rc, 0, "{out}");
    assert!(out.contains("by a.b@example.org"), "{out}");
    assert!(!r.mail.exists());
}

#[test]
fn an_address_that_is_not_a_plain_mailbox_is_never_passed_to_sendmail() {
    let r = repo("-oQ/x@example.org");
    let (rc, out) = run(&r, true);
    assert_eq!(rc, 1, "{out}");
    assert!(out.contains("not a plain mailbox: no reminder"), "{out}");
    assert!(!r.mail.exists());
}

#[test]
fn programs_are_named_by_absolute_path_and_a_clean_list_says_so() {
    let r = repo("a.b@example.org");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "force-flags", "--git", "git", "--repo"])
        .arg(&r.root)
        .arg(&r.list)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2));
    let clean = r.root.join("clean");
    std::fs::write(&clean, "A-1.eb\n").unwrap();
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "force-flags", "--git", GIT, "--repo"])
        .arg(&r.root)
        .arg(&clean)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&out.stdout).contains("no line forces a reinstall"));
}

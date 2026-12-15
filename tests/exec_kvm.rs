//! `eb-pipeline exec kvm` against a stand-in QEMU and virtiofsd.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

/// Not a test of its own: the stand-in virtiofsd runs this binary with
/// EB_KVM_TEST_SOCKET set, and it binds that socket and waits to be killed.
#[test]
fn socket_helper() {
    let Some(p) = std::env::var_os("EB_KVM_TEST_SOCKET") else {
        return;
    };
    let _l = std::os::unix::net::UnixListener::bind(p).unwrap();
    loop {
        std::thread::sleep(std::time::Duration::from_secs(60));
    }
}

fn write_exec(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// A runtime root, a KVM device, shares and a job, in one temporary tree.
struct Guest {
    dir: tempfile::TempDir,
}

impl Guest {
    fn new(qemu: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        for sub in ["rt/libexec", "rt/guest", "run", "rw", "ro", "logs", "arch"] {
            std::fs::create_dir_all(d.join(sub)).unwrap();
        }
        std::fs::write(d.join("kvm"), "").unwrap();
        write_exec(
            &d.join("rt/libexec/virtiofsd"),
            &format!(
                "#!/bin/sh\nfor a; do case $a in --socket-path=*) s=${{a#--socket-path=}};; esac; done\necho \"$*\" >> \"$EB_KVM_TEST_CALLS\"\nEB_KVM_TEST_SOCKET=$s exec {} --exact socket_helper --nocapture\n",
                std::env::current_exe().unwrap().display()
            ),
        );
        write_exec(&d.join("rt/libexec/qemu-kvm"), qemu);
        write_exec(&d.join("rw/job.sh"), "#!/bin/sh\n");
        Guest { dir }
    }
    fn p(&self, s: &str) -> PathBuf {
        self.dir.path().join(s)
    }
    /// The command with every option, except those `leave` names.
    fn cmd_without(&self, leave: &[&str]) -> Command {
        let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
        c.args(["exec", "kvm"]);
        if !leave.contains(&"--receipt-digest") {
            c.arg("--receipt-digest").arg("b".repeat(64));
        }
        if !leave.contains(&"--kvm-device") {
            c.arg("--kvm-device").arg(self.p("kvm"));
        }
        c.arg("--runtime-root")
            .arg(self.p("rt"))
            .arg("--ro")
            .arg(self.p("ro"))
            .arg("--rw")
            .arg(self.p("rw"))
            .arg("--logdir")
            .arg(self.p("logs"))
            .env("XDG_RUNTIME_DIR", self.p("run"))
            .env("EB_KVM_TEST_CALLS", self.p("calls"))
            .env("QEMU_ARGS", self.p("qemu-args"))
            .env_remove("KB_CPU")
            .env_remove("KB_RUNTIME_ROOT");
        c
    }
    fn cmd(&self) -> Command {
        self.cmd_without(&[])
    }
}

/// Records its arguments one per line and writes `KB_EXIT=$CODE` to the
/// status file, the second `-serial file:`.
const QEMU: &str = "#!/bin/sh\nfor a; do echo \"$a\"; done > \"$QEMU_ARGS\"\necho \"$LD_LIBRARY_PATH $QEMU_MODULE_DIR\" > \"$QEMU_ARGS.env\"\nfor a; do case $a in file:*status) echo \"KB_EXIT=${CODE:-0}\" > \"${a#file:}\";; esac; done\n[ -n \"$SLEEP\" ] && exec sleep \"$SLEEP\"\nexit 0\n";

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

fn run(c: &mut Command) -> Output {
    c.output().unwrap()
}

#[test]
fn the_guest_exit_status_is_the_job_status() {
    let g = Guest::new(QEMU);
    let o = run(g
        .cmd()
        .env("CODE", "7")
        .arg("--site-arch")
        .arg(std::fs::canonicalize(g.p("arch")).unwrap())
        .arg(g.p("rw/job.sh")));
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(7), "{err}");
    assert!(err.contains("kvm-job: exit 7 (logs:"), "{err}");
    let args = std::fs::read_to_string(g.p("qemu-args")).unwrap();
    let lines: Vec<&str> = args.lines().collect();
    let append = lines[lines.iter().position(|l| *l == "-append").unwrap() + 1];
    let rw = std::fs::canonicalize(g.p("rw")).unwrap();
    let ro = std::fs::canonicalize(g.p("ro")).unwrap();
    assert!(
        append.contains(&format!("kb.admission={}", "b".repeat(64))),
        "{append}"
    );
    assert!(
        append.contains(&format!("kb.share=s1:ro:{}", ro.display())),
        "{append}"
    );
    assert!(
        append.contains(&format!("kb.share=s2:rw:{}", rw.display())),
        "{append}"
    );
    assert!(
        append.contains(&format!("kb.job={}/job.sh", rw.display())),
        "{append}"
    );
    assert!(
        append.contains(&format!("kb.home={}", rw.display())),
        "{append}"
    );
    assert!(append.contains(" kb.arch="), "{append}");
    assert!(lines.contains(&"-nic") && lines.contains(&"none"));
    assert!(lines.iter().any(|l| l.ends_with(",enforce")));
    let rt = std::fs::canonicalize(g.p("rt")).unwrap();
    assert_eq!(
        std::fs::read_to_string(g.p("qemu-args.env"))
            .unwrap()
            .trim(),
        format!("{0}/lib {0}/lib/qemu-modules", rt.display())
    );
    let calls = std::fs::read_to_string(g.p("calls")).unwrap();
    assert_eq!(calls.lines().count(), 3, "{calls}");
    assert!(calls.lines().next().unwrap().contains("--readonly"));
    assert!(calls.lines().all(|l| l.contains("--posix-acl")), "{calls}");
    assert!(!calls.lines().nth(2).unwrap().contains("--readonly"));
    let info = std::fs::read_to_string(g.p("logs/run-info.txt")).unwrap();
    assert!(info.contains("qemu_exit=0 job_exit=7"), "{info}");
    assert!(
        std::fs::read_dir(g.p("run")).unwrap().next().is_none(),
        "the run directory is removed"
    );
}

#[test]
fn no_status_from_the_guest_is_125_and_a_timeout_is_124() {
    let g = Guest::new("#!/bin/sh\n[ -n \"$SLEEP\" ] && exec sleep \"$SLEEP\"\nexit 0\n");
    let o = run(g.cmd().arg(g.p("rw/job.sh")));
    assert_eq!(o.status.code(), Some(125), "{}", text(&o.stderr));
    let o = run(g
        .cmd()
        .env("SLEEP", "30")
        .args(["--timeout", "1"])
        .arg(g.p("rw/job.sh")));
    assert_eq!(o.status.code(), Some(124), "{}", text(&o.stderr));
}

#[test]
fn unsafe_requests_are_refused_before_a_guest_starts() {
    let g = Guest::new(QEMU);
    let job = g.p("rw/job.sh");
    let outside = g.p("logs/elsewhere.sh");
    write_exec(&outside, "#!/bin/sh\n");
    let comma = g.p("a,b");
    std::fs::create_dir(&comma).unwrap();
    let link = g.p("arch-link");
    std::os::unix::fs::symlink(g.p("arch"), &link).unwrap();
    let cases: Vec<(Vec<std::ffi::OsString>, &str)> = vec![
        (
            vec![
                "--cpu".into(),
                "Icelake-Server-v7".into(),
                job.clone().into(),
            ],
            ",enforce",
        ),
        (
            vec!["--cpu".into(), "host,enforce".into(), job.clone().into()],
            "passthrough",
        ),
        (
            vec![
                "--kvm-device".into(),
                g.p("no-kvm").into(),
                job.clone().into(),
            ],
            "refusing to fall back to TCG",
        ),
        (
            vec!["--root".into(), g.p("rw").into(), outside.clone().into()],
            "not inside a shared directory",
        ),
        (
            vec!["--ro".into(), comma.clone().into(), job.clone().into()],
            "unsupported character",
        ),
        (
            vec![
                "--site-arch".into(),
                link.clone().into(),
                job.clone().into(),
            ],
            "not a physical directory",
        ),
        (vec![], "no job script given"),
    ];
    for (extra, want) in cases {
        let o = run(g.cmd_without(&["--kvm-device"]).args(&extra).args(
            if extra.first().is_some_and(|a| a == "--kvm-device") {
                vec![]
            } else {
                vec!["--kvm-device".into(), g.p("kvm").into_os_string()]
            },
        ));
        let err = text(&o.stderr);
        assert_eq!(o.status.code(), Some(2), "{want}: {err}");
        assert!(err.contains(want), "{want}: {err}");
    }
    let o = run(g
        .cmd_without(&["--receipt-digest"])
        .args(["--receipt-digest", "XYZ"])
        .arg(&job));
    assert_eq!(o.status.code(), Some(2));
    assert!(text(&o.stderr).contains("invalid admission receipt digest"));
    assert!(
        !g.p("qemu-args").exists(),
        "QEMU started for a refused request"
    );
}

#[test]
fn a_kernel_command_line_too_long_is_refused_with_its_parts() {
    let g = Guest::new(QEMU);
    let mut c = g.cmd();
    for i in 0..40 {
        let d = g.p(&format!("share-with-a-rather-long-name-{i:02}"));
        std::fs::create_dir(&d).unwrap();
        c.arg("--ro").arg(d);
    }
    let o = run(c.arg(g.p("rw/job.sh")));
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(2), "{err}");
    assert!(err.contains("kernel command line too long"), "{err}");
    assert!(err.contains("kvm-job: cmdline"), "{err}");
    assert!(!g.p("qemu-args").exists());
}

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

/// A 64-bit ELF header with one PT_LOAD and no interpreter.
fn static_elf() -> Vec<u8> {
    let mut elf = vec![0u8; 64 + 56];
    elf[..6].copy_from_slice(b"\x7fELF\x02\x01");
    elf[32] = 64;
    elf[54] = 56;
    elf[56] = 1;
    elf[64] = 1;
    elf
}

/// Like QEMU, and keeps a copy of the `-initrd` file in `$QEMU_ARGS.cpio`.
const QEMU_INITRD: &str = "#!/bin/sh\nprev=\nfor a; do [ \"$prev\" = -initrd ] && cp \"$a\" \"$QEMU_ARGS.cpio\"; prev=$a; done\nfor a; do echo \"$a\"; done > \"$QEMU_ARGS\"\nfor a; do case $a in file:*status) echo \"KB_EXIT=${CODE:-0}\" > \"${a#file:}\";; esac; done\nexit 0\n";

const SPEC: &str = r#"{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"]}"#;

#[test]
fn an_own_init_boots_from_an_initramfs_built_at_launch() {
    let g = Guest::new(QEMU_INITRD);
    std::fs::create_dir_all(g.p("rt/guest/modules")).unwrap();
    std::fs::write(g.p("rt/guest/modules/virtiofs.ko"), "V").unwrap();
    std::fs::write(g.p("rt/guest/modules/fuse.ko"), "F").unwrap();
    std::fs::write(g.p("init"), static_elf()).unwrap();
    std::fs::write(g.p("rw/job.json"), SPEC).unwrap();
    let o = run(g
        .cmd()
        .env("CODE", "3")
        .arg("--guest-init")
        .arg(g.p("init"))
        .args([
            "--guest-link",
            "/sw/eb=/opt/eb",
            "--guest-link",
            "/sw/arch=/opt/arch",
        ])
        .arg(g.p("rw/job.json")));
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(3), "{err}");
    let args = std::fs::read_to_string(g.p("qemu-args")).unwrap();
    let lines: Vec<&str> = args.lines().collect();
    let append = lines[lines.iter().position(|l| *l == "-append").unwrap() + 1];
    assert!(
        append.contains(" kb.view=/sw kb.link=/sw/eb:/opt/eb kb.link=/sw/arch:/opt/arch"),
        "{append}"
    );
    let initrd = lines[lines.iter().position(|l| *l == "-initrd").unwrap() + 1];
    assert!(initrd.ends_with("/initramfs.cpio"), "{initrd}");
    let cpio = std::fs::read(g.p("qemu-args.cpio")).unwrap();
    assert!(cpio.starts_with(b"070701"));
    let body = String::from_utf8_lossy(&cpio);
    assert!(body.contains("fuse.ko\nvirtiofs.ko\n"), "fuse loads first");
    assert!(body.contains("init\0"));
    assert!(
        std::fs::read_dir(g.p("run")).unwrap().next().is_none(),
        "the initramfs goes with the run directory"
    );
}

#[test]
fn an_own_init_needs_a_static_program_and_a_job_spec() {
    let g = Guest::new(QEMU_INITRD);
    std::fs::write(g.p("init"), static_elf()).unwrap();
    std::fs::write(g.p("rw/job.json"), SPEC).unwrap();
    let cases: Vec<(Vec<std::ffi::OsString>, &str)> = vec![
        (
            vec![
                "--guest-init".into(),
                g.p("rw/job.sh").into(),
                g.p("rw/job.json").into(),
            ],
            "not a static 64-bit ELF",
        ),
        (
            vec![
                "--guest-init".into(),
                g.p("init").into(),
                g.p("rw/job.sh").into(),
            ],
            "job.sh",
        ),
        (
            vec![
                "--guest-link".into(),
                "/sw/a=/b".into(),
                g.p("rw/job.sh").into(),
            ],
            "--guest-link needs --guest-init",
        ),
        (
            vec!["--guest-init".into(), g.p("init").into(), "--shell".into()],
            "runtime's own init",
        ),
        (
            vec![
                "--guest-init".into(),
                g.p("init").into(),
                "--guest-link".into(),
                "/sw/a=/b".into(),
                "--guest-link".into(),
                "/other/c=/d".into(),
                g.p("rw/job.json").into(),
            ],
            "the view of the others",
        ),
        (
            vec![
                "--guest-init".into(),
                g.p("init").into(),
                "--guest-link".into(),
                "/sw/a=/b:c".into(),
                g.p("rw/job.json").into(),
            ],
            "without ..",
        ),
    ];
    for (args, want) in cases {
        let o = run(g.cmd().args(&args));
        let err = text(&o.stderr);
        assert_eq!(o.status.code(), Some(2), "{args:?}: {err}");
        assert!(err.contains(want), "{args:?}: {err}");
    }
    assert!(!g.p("qemu-args").exists(), "no guest started");
}

#[test]
fn a_guest_job_runs_its_checks_then_its_program() {
    let dir = tempfile::tempdir().unwrap();
    let d = std::fs::canonicalize(dir.path()).unwrap();
    let spec = |checks: &str| {
        format!(
            r#"{{"schema":"eb-pipeline-guest-job-1","env":{{"KB_T":"x"}},"checks":[{checks}],"mkdirs":["{0}/a/b"],"cwd":"{0}/a","argv":["/usr/bin/env"]}}"#,
            d.display()
        )
    };
    std::fs::write(d.join("ok.json"), spec(r#"["/bin/true"]"#)).unwrap();
    let o = run(Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "guest-job"])
        .arg(d.join("ok.json")));
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert!(text(&o.stdout).lines().any(|l| l == "KB_T=x"));
    assert!(d.join("a/b").is_dir());
    std::fs::write(d.join("no.json"), spec(r#"["/bin/false"]"#)).unwrap();
    let o = run(Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "guest-job"])
        .arg(d.join("no.json")));
    assert_eq!(o.status.code(), Some(120), "{}", text(&o.stderr));
    assert!(text(&o.stdout).is_empty(), "the program never ran");
}

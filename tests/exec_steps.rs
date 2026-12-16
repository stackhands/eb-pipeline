//! `eb-pipeline exec`: the steps planned commands run on their node.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};

fn exec(step: &str) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
    c.args(["exec", step]);
    c
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

fn write_exec(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

// ------------------------------------------------------------------ job-dir

#[test]
fn the_first_refusal_of_the_job_directory_step_is_found_trimmed() {
    let log = "srun: error: node01: task 0: Exited with exit code 1\n  eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, which filesystems.job_dir names \r\neb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory\n";
    assert_eq!(
        eb_pipeline::resolve::job_dir_refusal(log),
        Some("eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, which filesystems.job_dir names")
    );
    assert_eq!(
        eb_pipeline::resolve::job_dir_refusal(
            "srun: error: node01: task 0: Exited with exit code 1\n"
        ),
        None
    );
    let o = exec("job-dir")
        .args(["--", "true"])
        .env_remove("SLURM_JOB_ID")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        eb_pipeline::resolve::job_dir_refusal(&text(&o.stderr)),
        Some("eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory")
    );
}

fn job_dir_run(resume: bool, job_dir: &str, restart: Option<&str>, cmd: &[&str]) -> Output {
    let mut c = exec("job-dir");
    if resume {
        c.arg("--resume");
    }
    c.arg("--")
        .args(cmd)
        .env("SLURM_JOB_ID", "9")
        .env("SLURM_JOB_USER", "alice")
        .env("EB_PIPELINE_JOB_DIR", job_dir)
        .env("EB_PIPELINE_WORKSPACE_REPO", "opt_easyconfigs")
        .env("EASYBUILD_BUILDPATH", "{job_dir}/build")
        .env("EASYBUILD_TMPDIR", "{job_dir}/tmp");
    match restart {
        Some(r) => c.env("SLURM_RESTART_COUNT", r),
        None => c.env_remove("SLURM_RESTART_COUNT"),
    };
    c.output().unwrap()
}

#[test]
fn a_requeued_job_uses_a_repository_qualified_workspace() {
    let root = tempfile::tempdir().unwrap();
    let parent = root.path().join("alice.9");
    std::fs::create_dir(&parent).unwrap();
    let template = format!("{}/{{user}}.{{job}}", root.path().display());
    let printenv = ["printenv", "EASYBUILD_BUILDPATH", "EASYBUILD_TMPDIR"];
    let first = job_dir_run(true, &template, Some("0"), &printenv);
    assert_eq!(first.status.code(), Some(0), "{}", text(&first.stderr));
    assert_eq!(
        text(&first.stdout),
        format!("{p}/build\n{p}/tmp\n", p = parent.display())
    );
    assert!(!parent.join("opt_easyconfigs.r0").exists());
    let second = job_dir_run(true, &template, Some("2"), &printenv);
    assert_eq!(second.status.code(), Some(0), "{}", text(&second.stderr));
    let qualified = parent.join("opt_easyconfigs.r2");
    assert!(qualified.is_dir(), "{}", qualified.display());
    assert_eq!(
        text(&second.stdout),
        format!("{q}/build\n{q}/tmp\n", q = qualified.display())
    );
    // Without --resume a requeued job keeps the directory itself.
    let plain = job_dir_run(false, &template, Some("2"), &printenv);
    assert_eq!(
        text(&plain.stdout),
        format!("{p}/build\n{p}/tmp\n", p = parent.display())
    );
}

#[test]
fn the_job_directory_step_refuses_a_symbolic_link_and_a_directory_of_another_user() {
    let root = tempfile::tempdir().unwrap();
    let real = root.path().join("real");
    std::fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, root.path().join("alice.9")).unwrap();
    for resume in [false, true] {
        let out = job_dir_run(
            resume,
            &format!("{}/{{user}}.{{job}}", root.path().display()),
            None,
            &["echo", "started"],
        );
        let err = text(&out.stderr);
        assert_eq!(out.status.code(), Some(1), "{err}");
        assert_eq!(text(&out.stdout), "");
        assert_eq!(
            eb_pipeline::resolve::job_dir_refusal(&err),
            Some(
                format!(
                    "eb-pipeline: job 9 has no directory {}/alice.9 that it can write to, which filesystems.job_dir names: it is a symbolic link",
                    root.path().display()
                )
                .as_str()
            )
        );
        let out = job_dir_run(
            resume,
            &real.display().to_string(),
            None,
            &["echo", "started"],
        );
        assert_eq!(text(&out.stdout), "started\n");
        // SAFETY: `geteuid` reads the process credentials and cannot fail.
        if unsafe { libc::geteuid() } != 0 {
            // The root directory belongs to root.
            let out = job_dir_run(resume, "/", None, &["echo", "started"]);
            let err = text(&out.stderr);
            assert_eq!(out.status.code(), Some(1), "{err}");
            assert_eq!(
                eb_pipeline::resolve::job_dir_refusal(&err),
                Some("eb-pipeline: job 9 has no directory / that it can write to, which filesystems.job_dir names: another user owns it")
            );
        }
    }
}

// ------------------------------------------------------------------ rebuild

fn rebuild(module: &Path, mode: &Path, staged: &[String], plain: &[&str]) -> Output {
    exec("rebuild")
        .arg("--module")
        .arg(module)
        .arg("--mode-file")
        .arg(mode)
        .arg("--staged")
        .arg(staged.len().to_string())
        .arg("--")
        .args(staged)
        .args(plain)
        .output()
        .unwrap()
}

#[test]
fn the_rebuild_step_picks_staged_or_plain_by_the_module_file_where_it_runs() {
    // A modules root under a link that resolves per node names another tree
    // on the node that runs eb-pipeline, so the build node decides.
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().join("all/Foo/1.0");
    let mode = dir.path().join("Foo-1.0.rebuild-mode");
    let staged: Vec<String> = ["printf", "%s|", "staged arg"].map(String::from).to_vec();
    let run = || {
        let o = rebuild(&base, &mode, &staged, &["printf", "%s|", "plain arg"]);
        assert!(o.status.success(), "{o:?}");
        (text(&o.stdout), std::fs::read_to_string(&mode).unwrap())
    };
    assert_eq!(run(), ("plain arg|".to_string(), "plain\n".to_string()));
    std::fs::create_dir_all(base.parent().unwrap()).unwrap();
    std::fs::write(base.with_extension("0.lua"), "-- module\n").unwrap();
    assert_eq!(run(), ("staged arg|".to_string(), "staged\n".to_string()));
}

#[test]
fn the_rebuild_step_hands_eb_staged_rebuild_the_physical_roots() {
    // eb-staged-rebuild refuses a root under a symbolic link; /sw/arch on
    // Snellius is a link that resolves per node.
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("arch/ZEN4/2026");
    std::fs::create_dir_all(real.join("all/Foo")).unwrap();
    std::fs::write(real.join("all/Foo/1.0.lua"), "-- module\n").unwrap();
    let link = dir.path().join("sw");
    std::os::unix::fs::symlink(dir.path().join("arch/ZEN4"), &link).unwrap();
    let logical = link.join("2026");
    let mode = dir.path().join("Foo-1.0.rebuild-mode");
    let staged = [
        "printf".to_string(),
        "%s|".into(),
        "--software".into(),
        logical.display().to_string(),
        "--modules".into(),
        logical.display().to_string(),
        "--state-root".into(),
        link.join("state").display().to_string(),
        "--".into(),
        "--software".into(),
        "Foo-1.0.eb".into(),
    ];
    let o = rebuild(
        &logical.join("all/Foo/1.0"),
        &mode,
        &staged,
        &["printf", "plain"],
    );
    assert!(o.status.success(), "{o:?}");
    let physical = std::fs::canonicalize(&real).unwrap();
    let arch = std::fs::canonicalize(dir.path().join("arch/ZEN4")).unwrap();
    assert_eq!(
        text(&o.stdout),
        format!(
            "--software|{p}|--modules|{p}|--state-root|{s}/state|--|--software|Foo-1.0.eb|",
            p = physical.display(),
            s = arch.display()
        )
    );
}

#[test]
fn the_rebuild_step_exits_70_when_it_cannot_record_its_choice() {
    let dir = tempfile::tempdir().unwrap();
    let o = rebuild(
        &dir.path().join("all/Foo/1.0"),
        &dir.path().join("missing/mode"),
        &["true".to_string()],
        &["true"],
    );
    assert_eq!(o.status.code(), Some(70), "{o:?}");
}

// ------------------------------------------------------------------ modules

/// Lmod's JSON interface: records each call; `load A` sets A_LOADED,
/// `purge` unsets STALE, `load Missing` fails.
const LMOD: &str = r#"#!/bin/sh
shift
echo "$*" >> "$CALLS"
case "$*" in
  purge) echo '{"alias":{},"env":{},"unset":["STALE"],"_mlstatus":true}' ;;
  "load A") echo '{"env":{"A_LOADED":"yes","MODULEPATH":"/m"},"unset":{},"_mlstatus":true}' ;;
  "load Missing") echo 'Lmod has detected the following error' >&2; echo '{"_mlstatus":false}'; exit 1 ;;
  *) echo '{"env":{},"unset":{},"_mlstatus":true}' ;;
esac
"#;

fn modules_run(dir: &Path, names: &str, extra: &[(&str, &str)]) -> Output {
    let lmod = dir.join("lmod");
    write_exec(&lmod, LMOD);
    let mut c = exec("modules");
    c.args(["--", "printenv", "A_LOADED", "MODULEPATH", "STALE"])
        .env("CALLS", dir.join("calls"))
        .env("EB_PIPELINE_LMOD_CMD", &lmod)
        .env("EB_PIPELINE_MODULES", names)
        .env("STALE", "1")
        .env_remove("EB_PIPELINE_UNUSE_PATH")
        .env_remove("EESSI_SITE_BOOTSTRAP_MODULEPATH");
    for (k, v) in extra {
        c.env(k, v);
    }
    c.output().unwrap()
}

fn calls(dir: &Path) -> Vec<String> {
    std::fs::read_to_string(dir.join("calls"))
        .unwrap_or_default()
        .lines()
        .map(String::from)
        .collect()
}

#[test]
fn the_modules_step_applies_what_lmod_sets_and_unsets() {
    let d = tempfile::tempdir().unwrap();
    let o = modules_run(
        d.path(),
        " A  B/1.0 ",
        &[("EESSI_SITE_BOOTSTRAP_MODULEPATH", "/boot")],
    );
    // printenv exits 1 for the unset STALE, after printing the others.
    assert_eq!(o.status.code(), Some(1), "{}", text(&o.stderr));
    assert_eq!(text(&o.stdout), "yes\n/m\n");
    assert_eq!(
        calls(d.path()),
        ["purge", "use /boot", "load A", "load B/1.0"]
    );
}

#[test]
fn a_module_that_does_not_load_stops_the_command() {
    let d = tempfile::tempdir().unwrap();
    let o = modules_run(d.path(), "Missing A", &[]);
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(1), "{err}");
    assert_eq!(text(&o.stdout), "");
    assert!(
        err.contains("Lmod has detected the following error"),
        "{err}"
    );
    assert!(
        err.contains("eb-pipeline: module load Missing: Lmod reported a failure"),
        "{err}"
    );
    assert_eq!(calls(d.path()), ["purge", "load Missing"]);
}

#[test]
fn the_modules_step_names_a_missing_lmod_command() {
    let o = exec("modules")
        .args(["--", "true"])
        .env_remove("EB_PIPELINE_LMOD_CMD")
        .env_remove("LMOD_CMD")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert!(text(&o.stderr).contains("set modules.lmod_cmd"), "{o:?}");
}

#[test]
fn unuse_path_clears_modulepath_before_the_purge() {
    let d = tempfile::tempdir().unwrap();
    let lmod = d.path().join("lmod");
    write_exec(
        &lmod,
        "#!/bin/sh\necho \"[$MODULEPATH]\" >> \"$CALLS\"\necho '{\"env\":{},\"unset\":{},\"_mlstatus\":true}'\n",
    );
    let o = exec("modules")
        .args(["--", "true"])
        .env("CALLS", d.path().join("calls"))
        .env("EB_PIPELINE_LMOD_CMD", &lmod)
        .env("EB_PIPELINE_UNUSE_PATH", "1")
        .env("MODULEPATH", "/site/modules")
        .env_remove("EB_PIPELINE_MODULES")
        .env_remove("EESSI_SITE_BOOTSTRAP_MODULEPATH")
        .output()
        .unwrap();
    assert!(o.status.success(), "{o:?}");
    assert_eq!(calls(d.path()), ["[]"]);
}

// ------------------------------------------------------------------ env-dump, capture, exec

#[test]
fn env_dump_writes_nul_separated_entries() {
    let d = tempfile::tempdir().unwrap();
    let f = d.path().join("env");
    let o = exec("env-dump")
        .arg(&f)
        .env("EB_TEST_VALUE", "a b\nc")
        .output()
        .unwrap();
    assert!(o.status.success(), "{o:?}");
    let bytes = std::fs::read(&f).unwrap();
    assert_eq!(bytes.last(), Some(&0));
    assert!(bytes
        .split(|b| *b == 0)
        .any(|e| e == b"EB_TEST_VALUE=a b\nc"));
}

#[test]
fn capture_puts_standard_output_in_the_file_and_keeps_the_status() {
    let d = tempfile::tempdir().unwrap();
    let f = d.path().join("out");
    std::fs::write(&f, "old content that is longer\n").unwrap();
    let o = exec("capture")
        .arg(&f)
        .args(["--", "sh", "-c", "echo probe; echo note >&2; exit 3"])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(3));
    assert_eq!(text(&o.stdout), "");
    assert_eq!(text(&o.stderr), "note\n");
    assert_eq!(std::fs::read_to_string(&f).unwrap(), "probe\n");
}

#[test]
fn a_command_that_cannot_run_exits_as_a_shell_would() {
    let d = tempfile::tempdir().unwrap();
    let o = exec("capture")
        .arg(d.path().join("out"))
        .args(["--", "/nonexistent/eb"])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(127), "{o:?}");
    assert!(text(&o.stderr).contains("eb-pipeline: cannot run /nonexistent/eb"));
    let plain = d.path().join("plain");
    std::fs::write(&plain, "not a program").unwrap();
    let o = exec("capture")
        .arg(d.path().join("out"))
        .arg("--")
        .arg(&plain)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(126), "{o:?}");
}

// ------------------------------------------------------------------ shard-paths

#[test]
fn shard_paths_appends_the_trees_and_robot_paths_of_its_environment() {
    let d = tempfile::tempdir().unwrap();
    let bin = d.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let sw = d.path().join("sw/modules/all");
    let site = d.path().join("site/2026.06/zen4/modules/all");
    std::fs::create_dir_all(&sw).unwrap();
    std::fs::create_dir_all(&site).unwrap();
    write_exec(
        &bin.join("eb"),
        "#!/bin/sh\n[ \"$1\" = --show-config ] || exit 9\necho \"robot-paths (E) = /r1, /r2\"\n",
    );
    let out = d.path().join("args");
    write_exec(
        &bin.join("record"),
        &format!(
            "#!/bin/sh\nfor a; do echo \"$a\"; done > {}\n",
            out.display()
        ),
    );
    let path = format!("{}:/usr/bin:/bin", bin.display());
    let o = exec("shard-paths")
        .args([
            "--modulepath-match=*/2026.06/*/modules/all",
            "--module-dir=${SW_ROOT}/modules/all",
            "--module-dir=${NOT_SET}/modules/all",
            "--robot-paths",
            "--build-robot-paths",
            "--",
            "record",
            "stack",
            "shard",
        ])
        .env("PATH", &path)
        .env("SW_ROOT", d.path().join("sw"))
        .env_remove("NOT_SET")
        .env(
            "MODULEPATH",
            format!("{}:/elsewhere/modules/all", site.display()),
        )
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    let args = std::fs::read_to_string(&out).unwrap();
    assert_eq!(
        args.lines().collect::<Vec<_>>(),
        [
            "stack",
            "shard",
            "--installed-modules-dir",
            &sw.display().to_string(),
            "--installed-modules-dir",
            &site.display().to_string(),
            "--easyconfigs",
            "/r2",
            "--easyconfigs",
            "/r1",
            "--build-robot-path",
            "/r1",
            "--build-robot-path",
            "/r2",
        ]
    );

    // No robot path from eb stops the step with 78, before the command.
    write_exec(
        &bin.join("eb"),
        "#!/bin/sh\necho \"buildpath (D) = /tmp\"\n",
    );
    std::fs::remove_file(&out).unwrap();
    let o = exec("shard-paths")
        .args(["--robot-paths", "--", "record"])
        .env("PATH", &path)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
    assert!(
        text(&o.stderr).contains("gave no robot path"),
        "{}",
        text(&o.stderr)
    );
    assert!(!out.exists());
}

// ------------------------------------------------------------------ commit-pins

#[test]
fn commit_pins_fetches_what_the_repository_lacks_then_runs_the_command() {
    let d = tempfile::tempdir().unwrap();
    let bin = d.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let calls = d.path().join("calls");
    // A git that records its arguments, has commit aaa.. and no other.
    write_exec(
        &bin.join("git"),
        &format!(
            "#!/bin/sh\necho \"$*\" >> {calls}\ncase \"$*\" in\n  clone*) mkdir -p \"$9\" ;;\n  *cat-file*{a}*) exit 0 ;;\n  *cat-file*) exit 1 ;;\n  *fetch*https://first*) exit 1 ;;\nesac\n",
            calls = calls.display(),
            a = "a".repeat(40)
        ),
    );
    let list = d.path().join("l.list");
    std::fs::write(
        &list,
        format!(
            "Foo-1.eb --from-commit={}\nBar-1.eb --from-commit={}\n",
            "a".repeat(40),
            "b".repeat(40)
        ),
    )
    .unwrap();
    let repo = d.path().join("cache/ec.git");
    let ran = d.path().join("ran");
    let path = format!("{}:/usr/bin:/bin", bin.display());
    let o = exec("commit-pins")
        .arg(format!("--git={}/git", bin.display()))
        .arg(format!("--repo={}", repo.display()))
        .args([
            "--url=https://first",
            "--fallback-url=https://second",
            "--branch=develop",
        ])
        .arg(format!("--list={}", list.display()))
        .args(["--", "touch"])
        .arg(&ran)
        .env("PATH", &path)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert!(ran.exists());
    assert!(d.path().join("cache/ec.git.lock").exists());
    let r = repo.display().to_string();
    let b = "b".repeat(40);
    let a = "a".repeat(40);
    assert_eq!(
        std::fs::read_to_string(&calls).unwrap().lines().collect::<Vec<_>>(),
        [
            format!("clone --bare --filter=blob:none --depth=1 --single-branch --branch develop https://first {r}"),
            format!("-C {r} cat-file -e {a}^{{commit}}"),
            format!("-C {r} cat-file -e {b}^{{commit}}"),
            format!("-C {r} fetch --filter=blob:none --depth=1 --no-tags https://first {b}"),
            format!("-C {r} fetch --filter=blob:none --depth=1 --no-tags https://second {b}"),
        ]
    );

    // A short pin is refused with 78 before git runs.
    std::fs::write(&list, "Foo-1.eb --from-commit=abc\n").unwrap();
    std::fs::remove_file(&calls).unwrap();
    let o = exec("commit-pins")
        .arg(format!("--git={}/git", bin.display()))
        .arg(format!("--repo={}", repo.display()))
        .args(["--url=https://first", "--branch=develop"])
        .arg(format!("--list={}", list.display()))
        .args(["--", "true"])
        .env("PATH", &path)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
    assert!(!calls.exists());
}

#[test]
fn commit_pins_runs_git_by_its_path_and_without_the_hosts_configuration() {
    let d = tempfile::tempdir().unwrap();
    let env_out = d.path().join("env");
    write_exec(
        &d.path().join("git"),
        &format!(
            "#!/bin/sh\necho \"$GIT_CONFIG_NOSYSTEM $GIT_CONFIG_GLOBAL $GIT_TERMINAL_PROMPT\" > {e}\ncase \"$*\" in clone*) /bin/mkdir -p \"$9\" ;; *cat-file*) exit 0 ;; esac\n",
            e = env_out.display()
        ),
    );
    let list = d.path().join("l.list");
    std::fs::write(
        &list,
        format!("Foo-1.eb --from-commit={}\n", "a".repeat(40)),
    )
    .unwrap();
    let repo = d.path().join("ec.git");
    let o = exec("commit-pins")
        .arg(format!("--git={}/git", d.path().display()))
        .arg(format!("--repo={}", repo.display()))
        .args(["--url=https://first", "--branch=develop"])
        .arg(format!("--list={}", list.display()))
        .args(["--", "/bin/true"])
        .env("PATH", "/nonexistent")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert_eq!(
        std::fs::read_to_string(&env_out).unwrap(),
        "1 /dev/null 0\n"
    );

    let o = exec("commit-pins")
        .args([
            "--git=git",
            "--repo=/x",
            "--url=https://first",
            "--branch=develop",
        ])
        .arg(format!("--list={}", list.display()))
        .args(["--", "/bin/true"])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
}

// ------------------------------------------------------- log-dir, clear-locks

#[test]
fn the_log_directory_step_creates_and_prints_the_physical_path() {
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("real");
    std::fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, dir.path().join("link")).unwrap();
    let o = exec("log-dir")
        .arg(dir.path().join("link/a/b"))
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    let want = std::fs::canonicalize(&real).unwrap().join("a/b");
    assert_eq!(text(&o.stdout), format!("{}\n", want.display()));
    assert!(want.is_dir());
    let o = exec("log-dir").arg("relative/dir").output().unwrap();
    assert_eq!(o.status.code(), Some(2));
}

#[test]
fn the_locks_step_removes_only_a_deep_locks_directory() {
    let dir = tempfile::tempdir().unwrap();
    let sw = dir.path().join("a/b/software");
    let locks = sw.join(".locks");
    std::fs::create_dir_all(locks.join("x.lock")).unwrap();
    let outside = dir.path().join("outside");
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(outside.join("keep"), "k").unwrap();
    std::os::unix::fs::symlink(&outside, locks.join("link")).unwrap();
    let o = exec("clear-locks")
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert!(!locks.exists() && sw.is_dir());
    assert!(outside.join("keep").is_file());
    let again = exec("clear-locks")
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(again.status.code(), Some(0));
    for bad in ["", "/a/b", "rel/a/b/c", "/a/../b/c"] {
        let o = exec("clear-locks")
            .env("EASYBUILD_INSTALLPATH_SOFTWARE", bad)
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(78), "{bad}: {}", text(&o.stderr));
    }
}

#[test]
fn the_locks_step_clears_the_lock_entries_of_the_versioned_trees() {
    let dir = tempfile::tempdir().unwrap();
    let prefix = dir.path().join("arch/H100/2026");
    let sw = prefix.join("software");
    let linux = prefix.join("versions/2026.06/software/linux/x86_64/amd/zen4");
    let cpu = linux.join("software/.locks");
    let gpu = linux.join("accel/nvidia/cc90/software/.locks");
    for l in [&cpu, &gpu] {
        std::fs::create_dir_all(l.join("PyTorch_2.10.lock")).unwrap();
        std::fs::create_dir_all(l.join("PyTorch_2.10.lock.retained-1")).unwrap();
        std::fs::create_dir_all(l.join("stale-LAMMPS-2")).unwrap();
    }
    // a lock inside an installed package is not the tree's and stays
    let inner = linux.join("software/Foo/1/.locks/x.lock");
    std::fs::create_dir_all(&inner).unwrap();
    let outside = dir.path().join("outside");
    std::fs::create_dir_all(outside.join("y.lock")).unwrap();
    std::os::unix::fs::symlink(&outside, linux.join("accel/link")).unwrap();
    let o = exec("clear-locks")
        .arg("--site-prefix")
        .arg(&prefix)
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    for l in [&cpu, &gpu] {
        assert!(!l.join("PyTorch_2.10.lock").exists(), "{}", l.display());
        assert!(l.join("PyTorch_2.10.lock.retained-1").is_dir());
        assert!(l.join("stale-LAMMPS-2").is_dir());
    }
    assert!(inner.is_dir());
    assert!(outside.join("y.lock").is_dir());
    let o = exec("clear-locks")
        .args(["--site-prefix", "/a/b"])
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(78), "{}", text(&o.stderr));
}

#[test]
fn the_clean_step_empties_both_deep_trees_and_keeps_dot_entries() {
    let dir = tempfile::tempdir().unwrap();
    let mods = dir.path().join("a/b/modules");
    let sw = dir.path().join("a/b/software");
    std::fs::create_dir_all(mods.join("all/GCC")).unwrap();
    std::fs::write(mods.join("all/GCC/15.lua"), "m").unwrap();
    std::fs::create_dir_all(sw.join("GCC/15/bin")).unwrap();
    std::fs::create_dir_all(sw.join(".locks")).unwrap();
    let outside = dir.path().join("outside");
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(outside.join("keep"), "k").unwrap();
    std::os::unix::fs::symlink(&outside, sw.join("link")).unwrap();
    let o = exec("clean-trees")
        .env("EASYBUILD_INSTALLPATH_MODULES", &mods)
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", text(&o.stderr));
    assert_eq!(std::fs::read_dir(&mods).unwrap().count(), 0);
    let left: Vec<_> = std::fs::read_dir(&sw)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(left, vec![std::ffi::OsString::from(".locks")]);
    assert!(outside.join("keep").is_file());
    let absent = exec("clean-trees")
        .env("EASYBUILD_INSTALLPATH_MODULES", dir.path().join("x/y/none"))
        .env("EASYBUILD_INSTALLPATH_SOFTWARE", &sw)
        .output()
        .unwrap();
    assert_eq!(absent.status.code(), Some(0), "{}", text(&absent.stderr));
    for bad in ["", "/a/b", "rel/a/b/c", "/a/../b/c"] {
        let o = exec("clean-trees")
            .env("EASYBUILD_INSTALLPATH_MODULES", &mods)
            .env("EASYBUILD_INSTALLPATH_SOFTWARE", bad)
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(78), "{bad}: {}", text(&o.stderr));
    }
    assert!(sw.join(".locks").is_dir());
}

// ------------------------------------------------------------ cache-finalize

/// Lmod for cache-finalize: records each call; `load Init` sets INIT=1,
/// `load Drift` changes PREFIX, `load Py` sets PYROOT to $ROOT.
const CACHE_LMOD: &str = r#"#!/bin/sh
shift
echo "$*" >> "$CALLS"
case "$*" in
  "load Init") echo '{"env":{"INIT":"1"},"unset":{},"_mlstatus":true}' ;;
  "load Drift") echo '{"env":{"PREFIX":"/elsewhere"},"unset":{},"_mlstatus":true}' ;;
  "load Py") printf '{"env":{"PYROOT":"%s"},"unset":{},"_mlstatus":true}\n' "$ROOT" ;;
  *) echo '{"env":{},"unset":{},"_mlstatus":true}' ;;
esac
"#;

fn sha256_hex(b: &[u8]) -> String {
    use sha2::Digest as _;
    sha2::Sha256::digest(b)
        .iter()
        .map(|x| format!("{x:02x}"))
        .collect()
}

struct CacheCase {
    dir: tempfile::TempDir,
}

impl CacheCase {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        write_exec(&d.join("lmod"), CACHE_LMOD);
        std::fs::write(d.join("config.json"), "{\"c\":1}\n").unwrap();
        std::fs::write(d.join("bindings.json"), "{\"b\":2}\n").unwrap();
        std::fs::create_dir(d.join("bin")).unwrap();
        write_exec(
            &d.join("bin/show"),
            "#!/bin/sh\necho \"args $*\"\necho \"op $EB_PIPELINE_CACHE_OPERATION\"\necho \"bind $EB_LMOD_CACHE_BINDINGS_SHA256\"\necho \"init $INIT\"\ncat \"$EB_PIPELINE_CACHE_BOUND_CONFIG\"\necho \"$EB_PIPELINE_CACHE_BOUND_CONFIG\" > \"$ROOT/copy-path\"\nexit 3\n",
        );
        CacheCase { dir }
    }
    fn cmd(&self) -> Command {
        let d = self.dir.path();
        let mut c = exec("cache-finalize");
        c.env("CALLS", d.join("calls"))
            .env("ROOT", d)
            .env("TMPDIR", d)
            .env("EB_PIPELINE_LMOD_CMD", d.join("lmod"))
            .env("EB_PIPELINE_CACHE_CONFIG", d.join("config.json"))
            .env(
                "EB_PIPELINE_CACHE_CONFIG_SHA256",
                sha256_hex(b"{\"c\":1}\n"),
            )
            .env("EB_PIPELINE_CACHE_BINDINGS", d.join("bindings.json"))
            .env(
                "EB_PIPELINE_CACHE_BINDINGS_SHA256",
                sha256_hex(b"{\"b\":2}\n"),
            )
            .env("EB_PIPELINE_CACHE_INIT_MODULE", "Init")
            .env("EB_PIPELINE_CACHE_MODULES", "Py")
            .env("EB_PIPELINE_CACHE_KEEP_ENV", "PREFIX UNSET_ONE")
            .env("PREFIX", "/site")
            .env_remove("UNSET_ONE")
            .env("EB_PIPELINE_RUN_ID", "Easy Run#7")
            .env("EB_PIPELINE_TARGET", "cpu")
            .args([
                "--",
                "${PYROOT}/bin/show",
                "--config",
                "${EB_PIPELINE_CACHE_BOUND_CONFIG}",
            ]);
        c
    }
}

#[test]
fn cache_finalize_loads_checks_and_hands_over_a_private_copy() {
    let k = CacheCase::new();
    let o = k.cmd().output().unwrap();
    let out = text(&o.stdout);
    assert_eq!(o.status.code(), Some(3), "{}{out}", text(&o.stderr));
    let copy = std::fs::read_to_string(k.dir.path().join("copy-path")).unwrap();
    let copy = copy.trim();
    assert!(out.contains(&format!("args --config {copy}\n")), "{out}");
    assert!(out.contains("op Easy_Run_7-cpu\n"), "{out}");
    assert!(
        out.contains(&format!("bind {}\n", sha256_hex(b"{\"b\":2}\n"))),
        "{out}"
    );
    assert!(out.contains("init 1\n{\"c\":1}\n"), "{out}");
    assert!(!Path::new(copy).exists(), "the private copy is removed");
    assert_eq!(calls(k.dir.path()), ["purge", "load Init", "load Py"]);
}

#[test]
fn cache_finalize_binds_the_module_env_table_into_the_copy() {
    let k = CacheCase::new();
    let d = k.dir.path();
    let config = b"{\"projection\": {\"root\": \"/v\"}, \"c\": 1}\n";
    std::fs::write(d.join("config.json"), config).unwrap();
    let table = r#"[{"module":"OpenMPI/*","provider":null,"reason":"why","set":{"SLURM_MPI_TYPE":"pmix"}}]"#;
    let o = k
        .cmd()
        .env("EB_PIPELINE_CACHE_CONFIG_SHA256", sha256_hex(config))
        .env("EB_PIPELINE_CACHE_MODULE_ENV", table)
        .output()
        .unwrap();
    let out = text(&o.stdout);
    assert_eq!(o.status.code(), Some(3), "{}{out}", text(&o.stderr));
    let json = &out[out.find("init 1\n").unwrap() + "init 1\n".len()..];
    let bound: serde_json::Value = serde_json::from_str(json).unwrap();
    assert_eq!(bound["c"], 1);
    assert_eq!(bound["projection"]["root"], "/v");
    assert_eq!(
        bound["projection"]["module_env"][0]["set"]["SLURM_MPI_TYPE"],
        "pmix"
    );
    // the pinned file itself is unchanged
    assert_eq!(std::fs::read(d.join("config.json")).unwrap(), config);
}

#[test]
fn cache_finalize_refuses_module_env_without_a_projection() {
    let k = CacheCase::new();
    let o = k
        .cmd()
        .env("EB_PIPELINE_CACHE_MODULE_ENV", "[]")
        .output()
        .unwrap();
    let err = text(&o.stderr);
    assert_eq!(o.status.code(), Some(78), "{err}");
    assert!(
        err.contains("needs a cache configuration with a projection"),
        "{err}"
    );
    assert!(
        !k.dir.path().join("copy-path").exists(),
        "the finaliser ran"
    );
}

/// A change to the environment of one cache-finalize case.
type Tweak = Box<dyn Fn(&mut Command)>;

#[test]
fn cache_finalize_refuses_before_the_finaliser_runs() {
    let k = CacheCase::new();
    let d = k.dir.path().to_path_buf();
    let cases: Vec<(Tweak, &str)> = vec![
        (
            Box::new(|c: &mut Command| {
                c.env("EB_PIPELINE_CACHE_CONFIG_SHA256", "0".repeat(64));
            }),
            "not the pinned",
        ),
        (
            Box::new(|c: &mut Command| {
                c.env_remove("EB_PIPELINE_CACHE_CONFIG_SHA256");
            }),
            "no pinned SHA-256",
        ),
        (
            Box::new(|c: &mut Command| {
                c.env("EB_PIPELINE_CACHE_BINDINGS_SHA256", "1".repeat(64));
            }),
            "not the pinned",
        ),
        (
            Box::new(|c: &mut Command| {
                c.env("EB_PIPELINE_CACHE_INIT_MODULE", "Drift");
            }),
            "changed PREFIX",
        ),
        (
            Box::new(|c: &mut Command| {
                c.env("EB_PIPELINE_CACHE_MODULES", "");
            }),
            "is not set",
        ),
    ];
    for (tweak, want) in cases {
        let mut c = k.cmd();
        tweak(&mut c);
        let o = c.output().unwrap();
        let err = text(&o.stderr);
        assert_eq!(o.status.code(), Some(78), "{want}: {err}");
        assert!(err.contains(want), "{want}: {err}");
        assert!(!d.join("copy-path").exists(), "{want}: the finaliser ran");
    }
    let left: Vec<_> = std::fs::read_dir(&d)
        .unwrap()
        .filter_map(|e| e.ok())
        .filter(|e| {
            e.file_name()
                .to_string_lossy()
                .starts_with("eb-pipeline-cache-config")
        })
        .collect();
    assert!(left.is_empty(), "a private copy was left behind");
}

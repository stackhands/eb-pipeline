"""Black-box CLI tests for `eb-pipeline exec` steps and easyblocks pins.

Ports the Rust contracts in:
- tests/exec_steps.rs
- tests/exec_clear_locks.rs
- tests/exec_force_flags.rs
- tests/exec_staged_prepare.rs
- tests/exec_update_checkout.rs
- tests/easyblocks_pins.rs (`run` materializes `--include-easyblocks-from-commit`)
"""

from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess
from pathlib import Path

from helpers import SiteFixture, run_bin, write_exec

GIT = "/usr/bin/git"
PIN_OPTION = "--include-easyblocks-from-commit"
JOB = "snel-nextProduction-build"
ASIDE = (
    "PyTorch_2.10.lock.stale-30587971",
    "PyTorch_2.10.lock.retained-30587971",
    "PyTorch_2.10.lock.quarantined-1",
)

LMOD = r"""#!/bin/sh
shift
echo "$*" >> "$CALLS"
case "$*" in
  purge) echo '{"alias":{},"env":{},"unset":["STALE"],"_mlstatus":true}' ;;
  "load A") echo '{"env":{"A_LOADED":"yes","MODULEPATH":"/m"},"unset":{},"_mlstatus":true}' ;;
  "load Missing") echo 'Lmod has detected the following error' >&2; echo '{"_mlstatus":false}'; exit 1 ;;
  *) echo '{"env":{},"unset":{},"_mlstatus":true}' ;;
esac
"""

CACHE_LMOD = r"""#!/bin/sh
shift
echo "$*" >> "$CALLS"
case "$*" in
  "load Init") echo '{"env":{"INIT":"1"},"unset":{},"_mlstatus":true}' ;;
  "load Drift") echo '{"env":{"PREFIX":"/elsewhere"},"unset":{},"_mlstatus":true}' ;;
  "load Py") printf '{"env":{"PYROOT":"%s"},"unset":{},"_mlstatus":true}\n' "$ROOT" ;;
  *) echo '{"env":{},"unset":{},"_mlstatus":true}' ;;
esac
"""

SHOW = r"""#!/bin/sh
echo "args $*"
echo "op $EB_PIPELINE_CACHE_OPERATION"
echo "bind $EB_LMOD_CACHE_BINDINGS_SHA256"
echo "init $INIT"
cat "$EB_PIPELINE_CACHE_BOUND_CONFIG"
echo "$EB_PIPELINE_CACHE_BOUND_CONFIG" > "$ROOT/copy-path"
exit 3
"""


def sh_quote(path: Path | str) -> str:
    text = os.fspath(path)
    return "'" + text.replace("'", "'\\''") + "'"


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def mode_of(path: Path) -> int:
    return stat.S_IMODE(path.lstat().st_mode)


def job_dir_refusal(log: str) -> str | None:
    """First trimmed line where exec job-dir says why it started no command."""
    for line in log.split("\n"):
        trimmed = line.strip(" \t\r")
        if "eb-pipeline: " in trimmed and "filesystems.job_dir names" in trimmed:
            return trimmed
    return None


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    return path.read_text(encoding="utf-8").splitlines()


def eb(*args: str, env: dict[str, str | None] | None = None, timeout: float = 30.0):
    return run_bin("eb-pipeline", args, env=env, timeout=timeout)


def job_dir_run(resume: bool, job_dir: str, restart: str | None, cmd: list[str]):
    args = ["exec", "job-dir"]
    if resume:
        args.append("--resume")
    args.extend(["--", *cmd])
    return eb(
        *args,
        env={
            "SLURM_JOB_ID": "9",
            "SLURM_JOB_USER": "alice",
            "EB_PIPELINE_JOB_DIR": job_dir,
            "EB_PIPELINE_WORKSPACE_REPO": "opt_easyconfigs",
            "EASYBUILD_BUILDPATH": "{job_dir}/build",
            "EASYBUILD_TMPDIR": "{job_dir}/tmp",
            "SLURM_RESTART_COUNT": restart,
        },
    )


def rebuild(module: Path, mode: Path, staged: list[str], plain: list[str]):
    return eb(
        "exec",
        "rebuild",
        "--module",
        str(module),
        "--mode-file",
        str(mode),
        "--staged",
        str(len(staged)),
        "--",
        *staged,
        *plain,
    )


def modules_run(directory: Path, names: str, extra: dict[str, str | None]):
    lmod = directory / "lmod"
    write_exec(lmod, LMOD)
    env: dict[str, str | None] = {
        "CALLS": str(directory / "calls"),
        "EB_PIPELINE_LMOD_CMD": str(lmod),
        "EB_PIPELINE_MODULES": names,
        "STALE": "1",
        "EB_PIPELINE_UNUSE_PATH": None,
        "EESSI_SITE_BOOTSTRAP_MODULEPATH": None,
        "LMOD_CMD": None,
    }
    env.update(extra)
    return eb("exec", "modules", "--", "printenv", "A_LOADED", "MODULEPATH", "STALE", env=env)


# ------------------------------------------------------------------ job-dir


def test_the_first_refusal_of_the_job_directory_step_is_found_trimmed(tmp_path: Path) -> None:
    log = (
        "srun: error: node01: task 0: Exited with exit code 1\n"
        "  eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, "
        "which filesystems.job_dir names \r\n"
        "eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory\n"
    )
    assert job_dir_refusal(log) == (
        "eb-pipeline: job 6 has no directory /local/alice.6 that it can write to, "
        "which filesystems.job_dir names"
    )
    assert job_dir_refusal("srun: error: node01: task 0: Exited with exit code 1\n") is None
    out = eb("exec", "job-dir", "--", "true", env={"SLURM_JOB_ID": None})
    assert out.returncode == 1
    assert job_dir_refusal(out.stderr) == (
        "eb-pipeline: SLURM_JOB_ID is not set, so filesystems.job_dir names no directory"
    )
    del tmp_path


def test_a_requeued_job_uses_a_repository_qualified_workspace(tmp_path: Path) -> None:
    root = tmp_path / "job"
    parent = root / "alice.9"
    parent.mkdir(parents=True, exist_ok=True)
    template = f"{root}/{{user}}.{{job}}"
    printenv = ["printenv", "EASYBUILD_BUILDPATH", "EASYBUILD_TMPDIR"]
    first = job_dir_run(True, template, "0", printenv)
    assert first.returncode == 0, first.stderr
    assert first.stdout == f"{parent}/build\n{parent}/tmp\n"
    assert not (parent / "opt_easyconfigs.r0").exists()
    second = job_dir_run(True, template, "2", printenv)
    assert second.returncode == 0, second.stderr
    qualified = parent / "opt_easyconfigs.r2"
    assert qualified.is_dir()
    assert second.stdout == f"{qualified}/build\n{qualified}/tmp\n"
    plain = job_dir_run(False, template, "2", printenv)
    assert plain.stdout == f"{parent}/build\n{parent}/tmp\n"


def test_the_job_directory_step_refuses_a_symbolic_link_and_a_directory_of_another_user(
    tmp_path: Path,
) -> None:
    root = tmp_path / "job"
    real = root / "real"
    real.mkdir(parents=True, exist_ok=True)
    os.symlink(real, root / "alice.9")
    template = f"{root}/{{user}}.{{job}}"
    for resume in (False, True):
        out = job_dir_run(resume, template, None, ["echo", "started"])
        assert out.returncode == 1, out.stderr
        assert out.stdout == ""
        assert job_dir_refusal(out.stderr) == (
            f"eb-pipeline: job 9 has no directory {root}/alice.9 that it can write to, "
            "which filesystems.job_dir names: it is a symbolic link"
        )
        out = job_dir_run(resume, str(real), None, ["echo", "started"])
        assert out.stdout == "started\n"
        if os.geteuid() != 0:
            out = job_dir_run(resume, "/", None, ["echo", "started"])
            assert out.returncode == 1, out.stderr
            assert job_dir_refusal(out.stderr) == (
                "eb-pipeline: job 9 has no directory / that it can write to, "
                "which filesystems.job_dir names: another user owns it"
            )


# ------------------------------------------------------------------ rebuild


def test_the_rebuild_step_picks_staged_or_plain_by_the_module_file_where_it_runs(
    tmp_path: Path,
) -> None:
    base = tmp_path / "all" / "Foo" / "1.0"
    mode = tmp_path / "Foo-1.0.rebuild-mode"
    staged = ["printf", "%s|", "staged arg"]
    plain = ["printf", "%s|", "plain arg"]

    def run_once() -> tuple[str, str]:
        out = rebuild(base, mode, staged, plain)
        assert out.returncode == 0, out.stderr
        return out.stdout, mode.read_text(encoding="utf-8")

    assert run_once() == ("plain arg|", "plain\n")
    base.parent.mkdir(parents=True, exist_ok=True)
    (base.parent / "1.0.lua").write_text("-- module\n", encoding="utf-8")
    assert run_once() == ("staged arg|", "staged\n")


def test_the_rebuild_step_hands_eb_staged_rebuild_the_physical_roots(tmp_path: Path) -> None:
    real = tmp_path / "arch" / "ZEN4" / "2026"
    (real / "all" / "Foo").mkdir(parents=True, exist_ok=True)
    (real / "all" / "Foo" / "1.0.lua").write_text("-- module\n", encoding="utf-8")
    link = tmp_path / "sw"
    os.symlink(tmp_path / "arch" / "ZEN4", link)
    logical = link / "2026"
    mode = tmp_path / "Foo-1.0.rebuild-mode"
    staged = [
        "printf",
        "%s|",
        "--software",
        str(logical),
        "--modules",
        str(logical),
        "--state-root",
        str(link / "state"),
        "--",
        "--software",
        "Foo-1.0.eb",
    ]
    out = rebuild(logical / "all" / "Foo" / "1.0", mode, staged, ["printf", "plain"])
    assert out.returncode == 0, out.stderr
    physical = real.resolve(strict=True)
    arch = (tmp_path / "arch" / "ZEN4").resolve(strict=True)
    assert out.stdout == (
        f"--software|{physical}|--modules|{physical}|--state-root|{arch}/state|"
        "--|--software|Foo-1.0.eb|"
    )


def test_the_rebuild_step_exits_70_when_it_cannot_record_its_choice(tmp_path: Path) -> None:
    out = rebuild(
        tmp_path / "all" / "Foo" / "1.0",
        tmp_path / "missing" / "mode",
        ["true"],
        ["true"],
    )
    assert out.returncode == 70, out.stderr


# ------------------------------------------------------------------ modules


def test_the_modules_step_applies_what_lmod_sets_and_unsets(tmp_path: Path) -> None:
    out = modules_run(tmp_path, " A  B/1.0 ", {"EESSI_SITE_BOOTSTRAP_MODULEPATH": "/boot"})
    assert out.returncode == 1, out.stderr
    assert out.stdout == "yes\n/m\n"
    assert read_lines(tmp_path / "calls") == ["purge", "use /boot", "load A", "load B/1.0"]


def test_a_module_that_does_not_load_stops_the_command(tmp_path: Path) -> None:
    out = modules_run(tmp_path, "Missing A", {})
    assert out.returncode == 1, out.stderr
    assert out.stdout == ""
    assert "Lmod has detected the following error" in out.stderr
    assert "eb-pipeline: module load Missing: Lmod reported a failure" in out.stderr
    assert read_lines(tmp_path / "calls") == ["purge", "load Missing"]


def test_the_modules_step_names_a_missing_lmod_command(tmp_path: Path) -> None:
    out = eb(
        "exec",
        "modules",
        "--",
        "true",
        env={"EB_PIPELINE_LMOD_CMD": None, "LMOD_CMD": None},
    )
    assert out.returncode == 1
    assert "set modules.lmod_cmd" in out.stderr
    del tmp_path


def test_unuse_path_clears_modulepath_before_the_purge(tmp_path: Path) -> None:
    lmod = tmp_path / "lmod"
    write_exec(
        lmod,
        "#!/bin/sh\n"
        'echo "[$MODULEPATH]" >> "$CALLS"\n'
        "echo '{\"env\":{},\"unset\":{},\"_mlstatus\":true}'\n",
    )
    out = eb(
        "exec",
        "modules",
        "--",
        "true",
        env={
            "CALLS": str(tmp_path / "calls"),
            "EB_PIPELINE_LMOD_CMD": str(lmod),
            "EB_PIPELINE_UNUSE_PATH": "1",
            "MODULEPATH": "/site/modules",
            "EB_PIPELINE_MODULES": None,
            "EESSI_SITE_BOOTSTRAP_MODULEPATH": None,
            "LMOD_CMD": None,
        },
    )
    assert out.returncode == 0, out.stderr
    assert read_lines(tmp_path / "calls") == ["[]"]


# ------------------------------------------------------------------ env-dump, capture


def test_env_dump_writes_nul_separated_entries(tmp_path: Path) -> None:
    env_file = tmp_path / "env"
    out = eb("exec", "env-dump", str(env_file), env={"EB_TEST_VALUE": "a b\nc"})
    assert out.returncode == 0, out.stderr
    data = env_file.read_bytes()
    assert data[-1:] == b"\x00"
    assert b"EB_TEST_VALUE=a b\nc" in data.split(b"\x00")


def test_capture_puts_standard_output_in_the_file_and_keeps_the_status(tmp_path: Path) -> None:
    captured = tmp_path / "out"
    captured.write_text("old content that is longer\n", encoding="utf-8")
    out = eb(
        "exec",
        "capture",
        str(captured),
        "--",
        "sh",
        "-c",
        "echo probe; echo note >&2; exit 3",
    )
    assert out.returncode == 3
    assert out.stdout == ""
    assert out.stderr == "note\n"
    assert captured.read_text(encoding="utf-8") == "probe\n"


def test_a_command_that_cannot_run_exits_as_a_shell_would(tmp_path: Path) -> None:
    out = eb("exec", "capture", str(tmp_path / "out"), "--", "/nonexistent/eb")
    assert out.returncode == 127, out.stderr
    assert "eb-pipeline: cannot run /nonexistent/eb" in out.stderr
    plain = tmp_path / "plain"
    plain.write_text("not a program", encoding="utf-8")
    out = eb("exec", "capture", str(tmp_path / "out"), "--", str(plain))
    assert out.returncode == 126, out.stderr


# ------------------------------------------------------------------ shard-paths


def test_shard_paths_appends_the_trees_and_robot_paths_of_its_environment(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    sw = tmp_path / "sw" / "modules" / "all"
    site = tmp_path / "site" / "2026.06" / "zen4" / "modules" / "all"
    sw.mkdir(parents=True, exist_ok=True)
    site.mkdir(parents=True, exist_ok=True)
    write_exec(
        bin_dir / "eb",
        "#!/bin/sh\n[ \"$1\" = --show-config ] || exit 9\necho \"robot-paths (E) = /r1, /r2\"\n",
    )
    recorded = tmp_path / "args"
    write_exec(
        bin_dir / "record",
        "#!/bin/sh\nfor a; do echo \"$a\"; done > " + sh_quote(recorded) + "\n",
    )
    path = f"{bin_dir}:/usr/bin:/bin"
    out = eb(
        "exec",
        "shard-paths",
        "--modulepath-match=*/2026.06/*/modules/all",
        "--module-dir=${SW_ROOT}/modules/all",
        "--module-dir=${NOT_SET}/modules/all",
        "--robot-paths",
        "--build-robot-paths",
        "--",
        "record",
        "stack",
        "shard",
        env={
            "PATH": path,
            "SW_ROOT": str(tmp_path / "sw"),
            "NOT_SET": None,
            "MODULEPATH": f"{site}:/elsewhere/modules/all",
        },
    )
    assert out.returncode == 0, out.stderr
    assert recorded.read_text(encoding="utf-8").splitlines() == [
        "stack",
        "shard",
        "--installed-modules-dir",
        str(sw),
        "--installed-modules-dir",
        str(site),
        "--easyconfigs",
        "/r2",
        "--easyconfigs",
        "/r1",
        "--build-robot-path",
        "/r1",
        "--build-robot-path",
        "/r2",
    ]
    write_exec(bin_dir / "eb", "#!/bin/sh\necho \"buildpath (D) = /tmp\"\n")
    recorded.unlink()
    out = eb(
        "exec",
        "shard-paths",
        "--robot-paths",
        "--",
        "record",
        env={"PATH": path},
    )
    assert out.returncode == 78, out.stderr
    assert "gave no robot path" in out.stderr
    assert not recorded.exists()


# ------------------------------------------------------------------ commit-pins


def test_commit_pins_fetches_what_the_repository_lacks_then_runs_the_command(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    calls = tmp_path / "calls"
    present = "a" * 40
    missing = "b" * 40
    write_exec(
        bin_dir / "git",
        "#!/bin/sh\n"
        f"echo \"$*\" >> {sh_quote(calls)}\n"
        'case "$*" in\n'
        '  clone*) mkdir -p "$9" ;;\n'
        f"  *cat-file*{present}*) exit 0 ;;\n"
        "  *cat-file*) exit 1 ;;\n"
        "  *fetch*https://first*) exit 1 ;;\n"
        "esac\n",
    )
    listing = tmp_path / "l.list"
    listing.write_text(
        f"Foo-1.eb --from-commit={present}\nBar-1.eb --from-commit={missing}\n",
        encoding="utf-8",
    )
    repo = tmp_path / "cache" / "ec.git"
    ran = tmp_path / "ran"
    path = f"{bin_dir}:/usr/bin:/bin"
    out = eb(
        "exec",
        "commit-pins",
        f"--git={bin_dir}/git",
        f"--repo={repo}",
        "--url=https://first",
        "--fallback-url=https://second",
        "--branch=develop",
        f"--list={listing}",
        "--",
        "touch",
        str(ran),
        env={"PATH": path},
    )
    assert out.returncode == 0, out.stderr
    assert ran.exists()
    assert (tmp_path / "cache" / "ec.git.lock").exists()
    repo_s = str(repo)
    assert calls.read_text(encoding="utf-8").splitlines() == [
        f"clone --bare --filter=blob:none --depth=1 --single-branch --branch develop https://first {repo_s}",
        f"-C {repo_s} cat-file -e {present}^{{commit}}",
        f"-C {repo_s} cat-file -e {missing}^{{commit}}",
        f"-C {repo_s} fetch --filter=blob:none --depth=1 --no-tags https://first {missing}",
        f"-C {repo_s} fetch --filter=blob:none --depth=1 --no-tags https://second {missing}",
    ]
    listing.write_text("Foo-1.eb --from-commit=abc\n", encoding="utf-8")
    calls.unlink()
    out = eb(
        "exec",
        "commit-pins",
        f"--git={bin_dir}/git",
        f"--repo={repo}",
        "--url=https://first",
        "--branch=develop",
        f"--list={listing}",
        "--",
        "true",
        env={"PATH": path},
    )
    assert out.returncode == 78, out.stderr
    assert not calls.exists()


def test_commit_pins_runs_git_by_its_path_and_without_the_hosts_configuration(tmp_path: Path) -> None:
    env_out = tmp_path / "env"
    write_exec(
        tmp_path / "git",
        "#!/bin/sh\n"
        f"echo \"$GIT_CONFIG_NOSYSTEM $GIT_CONFIG_GLOBAL $GIT_TERMINAL_PROMPT\" > {sh_quote(env_out)}\n"
        'case "$*" in clone*) /bin/mkdir -p "$9" ;; *cat-file*) exit 0 ;; esac\n',
    )
    listing = tmp_path / "l.list"
    listing.write_text(f"Foo-1.eb --from-commit={'a' * 40}\n", encoding="utf-8")
    repo = tmp_path / "ec.git"
    out = eb(
        "exec",
        "commit-pins",
        f"--git={tmp_path}/git",
        f"--repo={repo}",
        "--url=https://first",
        "--branch=develop",
        f"--list={listing}",
        "--",
        "/bin/true",
        env={"PATH": "/nonexistent"},
    )
    assert out.returncode == 0, out.stderr
    assert env_out.read_text(encoding="utf-8") == "1 /dev/null 0\n"
    out = eb(
        "exec",
        "commit-pins",
        "--git=git",
        "--repo=/x",
        "--url=https://first",
        "--branch=develop",
        f"--list={listing}",
        "--",
        "/bin/true",
    )
    assert out.returncode == 78, out.stderr


# ------------------------------------------------------------------ log-dir, clean-trees


def test_the_log_directory_step_creates_and_prints_the_physical_path(tmp_path: Path) -> None:
    real = tmp_path / "real"
    real.mkdir(parents=True, exist_ok=True)
    os.symlink(real, tmp_path / "link")
    out = eb("exec", "log-dir", str(tmp_path / "link" / "a" / "b"))
    assert out.returncode == 0, out.stderr
    want = real.resolve(strict=True) / "a" / "b"
    assert out.stdout == f"{want}\n"
    assert want.is_dir()
    out = eb("exec", "log-dir", "relative/dir")
    assert out.returncode == 2


def test_the_clean_step_empties_both_deep_trees_and_keeps_dot_entries(tmp_path: Path) -> None:
    mods = tmp_path / "a" / "b" / "modules"
    sw = tmp_path / "a" / "b" / "software"
    (mods / "all" / "GCC").mkdir(parents=True, exist_ok=True)
    (mods / "all" / "GCC" / "15.lua").write_text("m", encoding="utf-8")
    (sw / "GCC" / "15" / "bin").mkdir(parents=True, exist_ok=True)
    (sw / ".locks").mkdir(parents=True, exist_ok=True)
    outside = tmp_path / "outside"
    outside.mkdir(parents=True, exist_ok=True)
    (outside / "keep").write_text("k", encoding="utf-8")
    os.symlink(outside, sw / "link")
    out = eb(
        "exec",
        "clean-trees",
        env={
            "EASYBUILD_INSTALLPATH_MODULES": str(mods),
            "EASYBUILD_INSTALLPATH_SOFTWARE": str(sw),
        },
    )
    assert out.returncode == 0, out.stderr
    assert list(mods.iterdir()) == []
    assert [entry.name for entry in sw.iterdir()] == [".locks"]
    assert (outside / "keep").is_file()
    absent = eb(
        "exec",
        "clean-trees",
        env={
            "EASYBUILD_INSTALLPATH_MODULES": str(tmp_path / "x" / "y" / "none"),
            "EASYBUILD_INSTALLPATH_SOFTWARE": str(sw),
        },
    )
    assert absent.returncode == 0, absent.stderr
    for bad in ("", "/a/b", "rel/a/b/c", "/a/../b/c"):
        refused = eb(
            "exec",
            "clean-trees",
            env={
                "EASYBUILD_INSTALLPATH_MODULES": str(mods),
                "EASYBUILD_INSTALLPATH_SOFTWARE": bad,
            },
        )
        assert refused.returncode == 78, f"{bad}: {refused.stderr}"
    assert (sw / ".locks").is_dir()


# ------------------------------------------------------------ cache-finalize


class CacheCase:
    def __init__(self, directory: Path) -> None:
        self.dir = directory
        write_exec(directory / "lmod", CACHE_LMOD)
        (directory / "config.json").write_bytes(b'{"c":1}\n')
        (directory / "bindings.json").write_bytes(b'{"b":2}\n')
        (directory / "bin").mkdir(parents=True, exist_ok=True)
        write_exec(directory / "bin" / "show", SHOW)

    def env(self) -> dict[str, str | None]:
        config = (self.dir / "config.json").read_bytes()
        bindings = (self.dir / "bindings.json").read_bytes()
        return {
            "CALLS": str(self.dir / "calls"),
            "ROOT": str(self.dir),
            "TMPDIR": str(self.dir),
            "EB_PIPELINE_LMOD_CMD": str(self.dir / "lmod"),
            "EB_PIPELINE_CACHE_CONFIG": str(self.dir / "config.json"),
            "EB_PIPELINE_CACHE_CONFIG_SHA256": sha256_hex(config),
            "EB_PIPELINE_CACHE_BINDINGS": str(self.dir / "bindings.json"),
            "EB_PIPELINE_CACHE_BINDINGS_SHA256": sha256_hex(bindings),
            "EB_PIPELINE_CACHE_INIT_MODULE": "Init",
            "EB_PIPELINE_CACHE_MODULES": "Py",
            "EB_PIPELINE_CACHE_KEEP_ENV": "PREFIX UNSET_ONE",
            "PREFIX": "/site",
            "UNSET_ONE": None,
            "EB_PIPELINE_RUN_ID": "Easy Run#7",
            "EB_PIPELINE_TARGET": "cpu",
            "LMOD_CMD": None,
        }

    def run(self, env: dict[str, str | None] | None = None):
        merged = self.env()
        if env:
            merged.update(env)
        return eb(
            "exec",
            "cache-finalize",
            "--",
            "${PYROOT}/bin/show",
            "--config",
            "${EB_PIPELINE_CACHE_BOUND_CONFIG}",
            env=merged,
        )


def test_cache_finalize_loads_checks_and_hands_over_a_private_copy(tmp_path: Path) -> None:
    case = CacheCase(tmp_path)
    out = case.run()
    assert out.returncode == 3, out.stderr + out.stdout
    copy = (tmp_path / "copy-path").read_text(encoding="utf-8").strip()
    assert f"args --config {copy}\n" in out.stdout
    assert "op Easy_Run_7-cpu\n" in out.stdout
    assert f"bind {sha256_hex(b'{\"b\":2}\n')}\n" in out.stdout
    assert 'init 1\n{"c":1}\n' in out.stdout
    assert not Path(copy).exists()
    assert read_lines(tmp_path / "calls") == ["purge", "load Init", "load Py"]


def test_cache_finalize_binds_the_module_env_table_into_the_copy(tmp_path: Path) -> None:
    case = CacheCase(tmp_path)
    config = b'{"projection": {"root": "/v"}, "c": 1}\n'
    (tmp_path / "config.json").write_bytes(config)
    table = (
        '[{"module":"OpenMPI/*","provider":null,"reason":"why",'
        '"set":{"SLURM_MPI_TYPE":"pmix"}}]'
    )
    out = case.run(
        {
            "EB_PIPELINE_CACHE_CONFIG_SHA256": sha256_hex(config),
            "EB_PIPELINE_CACHE_MODULE_ENV": table,
        }
    )
    assert out.returncode == 3, out.stderr + out.stdout
    marker = "init 1\n"
    start = out.stdout.find(marker)
    assert start >= 0, out.stdout
    bound = json.loads(out.stdout[start + len(marker) :])
    assert bound["c"] == 1
    assert bound["projection"]["root"] == "/v"
    assert bound["projection"]["module_env"][0]["set"]["SLURM_MPI_TYPE"] == "pmix"
    assert (tmp_path / "config.json").read_bytes() == config


def test_cache_finalize_refuses_module_env_without_a_projection(tmp_path: Path) -> None:
    case = CacheCase(tmp_path)
    out = case.run({"EB_PIPELINE_CACHE_MODULE_ENV": "[]"})
    assert out.returncode == 78, out.stderr
    assert "needs a cache configuration with a projection" in out.stderr
    assert not (tmp_path / "copy-path").exists()


def test_cache_finalize_refuses_before_the_finaliser_runs(tmp_path: Path) -> None:
    case = CacheCase(tmp_path)

    def bad_config(env: dict[str, str | None]) -> None:
        env["EB_PIPELINE_CACHE_CONFIG_SHA256"] = "0" * 64

    def no_config(env: dict[str, str | None]) -> None:
        env.pop("EB_PIPELINE_CACHE_CONFIG_SHA256", None)

    def bad_bindings(env: dict[str, str | None]) -> None:
        env["EB_PIPELINE_CACHE_BINDINGS_SHA256"] = "1" * 64

    def drift(env: dict[str, str | None]) -> None:
        env["EB_PIPELINE_CACHE_INIT_MODULE"] = "Drift"

    def no_modules(env: dict[str, str | None]) -> None:
        env["EB_PIPELINE_CACHE_MODULES"] = ""

    cases = (
        (bad_config, "not the pinned"),
        (no_config, "no pinned SHA-256"),
        (bad_bindings, "not the pinned"),
        (drift, "changed PREFIX"),
        (no_modules, "is not set"),
    )
    for tweak, want in cases:
        env = case.env()
        tweak(env)
        out = eb(
            "exec",
            "cache-finalize",
            "--",
            "${PYROOT}/bin/show",
            "--config",
            "${EB_PIPELINE_CACHE_BOUND_CONFIG}",
            env=env,
        )
        assert out.returncode == 78, f"{want}: {out.stderr}"
        assert want in out.stderr, f"{want}: {out.stderr}"
        assert not (tmp_path / "copy-path").exists(), want
    left = [entry for entry in tmp_path.iterdir() if entry.name.startswith("eb-pipeline-cache-config")]
    assert left == []


# ------------------------------------------------------------------ clear-locks


class LockTree:
    def __init__(self, directory: Path, jobs: str, code: int) -> None:
        self.dir = directory
        self.squeue = directory / "squeue"
        self.calls_path = directory / "calls"
        write_exec(
            self.squeue,
            "#!/bin/sh\n"
            f"echo \"$*\" >> {sh_quote(self.calls_path)}\n"
            f"printf '{jobs}'\n"
            f"exit {code}\n",
        )

    def path(self, rel: str) -> Path:
        return self.dir / rel

    def clear(self, sw: Path | str, prefix: Path | None = None, *, job_id: str | None = None):
        args = ["exec", "clear-locks", "--job-name", JOB, "--squeue", str(self.squeue)]
        if prefix is not None:
            args.extend(["--site-prefix", str(prefix)])
        env: dict[str, str | None] = {
            "EASYBUILD_INSTALLPATH_SOFTWARE": str(sw),
            "SLURM_JOB_ID": job_id,
        }
        return eb(*args, env=env)

    def calls(self) -> str:
        if not self.calls_path.exists():
            return ""
        return self.calls_path.read_text(encoding="utf-8")


def fill_locks(locks: Path) -> None:
    (locks / "PyTorch_2.10.lock").mkdir(parents=True, exist_ok=True)
    for name in ASIDE:
        (locks / name).mkdir(parents=True, exist_ok=True)


def assert_aside_kept(locks: Path) -> None:
    for name in ASIDE:
        assert (locks / name).is_dir(), f"{locks}/{name}"


def test_a_lock_whose_owner_is_gone_is_removed_and_set_aside_entries_stay(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "500:other-job\\n501:snel-nextProduction-shard\\n", 0)
    sw = tree.path("a/b/software")
    locks = sw / ".locks"
    fill_locks(locks)
    outside = tree.path("outside")
    (outside / "keep.lock").mkdir(parents=True, exist_ok=True)
    os.symlink(outside, locks / "link.lock")
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert not (locks / "PyTorch_2.10.lock").exists(), out.stderr
    assert "removed" in out.stderr
    assert_aside_kept(locks)
    assert not (locks / "link.lock").exists()
    assert (outside / "keep.lock").is_dir()
    assert tree.calls() == (
        f"--all -h -u {os.getuid()} -t RUNNING,SUSPENDED,STOPPED,COMPLETING -o %i:%j\n"
    )


def test_a_live_build_job_keeps_every_lock_and_is_named(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, f"30587970:other\\n30587971:{JOB}\\n", 0)
    prefix = tree.path("arch/H100/2026")
    sw = prefix / "software"
    top = sw / ".locks"
    gpu = prefix / (
        "versions/2026.06/software/linux/x86_64/amd/zen4/accel/nvidia/cc90/software/.locks"
    )
    fill_locks(top)
    fill_locks(gpu)
    out = tree.clear(sw, prefix)
    assert out.returncode == 0, out.stderr
    for locks in (top, gpu):
        assert (locks / "PyTorch_2.10.lock").is_dir(), out.stderr
        assert_aside_kept(locks)
        kept = (
            f"kept {locks / 'PyTorch_2.10.lock'}: "
            f"build job 30587971 ({JOB}) is alive and may hold it"
        )
        assert kept in out.stderr, out.stderr
    assert "removed" not in out.stderr


def test_the_job_this_step_runs_in_holds_no_lock(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, f"777:{JOB}\\n", 0)
    sw = tree.path("a/b/software")
    locks = sw / ".locks"
    fill_locks(locks)
    out = tree.clear(sw, job_id="777")
    assert out.returncode == 0, out.stderr
    assert not (locks / "PyTorch_2.10.lock").exists()


def test_locks_stay_when_squeue_cannot_answer(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 1)
    sw = tree.path("a/b/software")
    locks = sw / ".locks"
    fill_locks(locks)
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert (locks / "PyTorch_2.10.lock").is_dir()
    assert "cannot tell whether a build job holds the locks" in out.stderr


def test_squeue_is_not_asked_without_a_lock(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    (sw / ".locks" / "x.lock.stale-1").mkdir(parents=True, exist_ok=True)
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert tree.calls() == ""
    out = tree.clear(tree.path("a/b/absent"))
    assert out.returncode == 0, out.stderr
    assert tree.calls() == ""


def test_the_lock_entries_of_the_versioned_trees_go_down_to_depth_six(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 0)
    prefix = tree.path("arch/H100/2026")
    sw = prefix / "software"
    linux = prefix / "versions/2026.06/software/linux/x86_64/amd/zen4"
    cpu = linux / "software" / ".locks"
    gpu = linux / "accel" / "nvidia" / "cc90" / "software" / ".locks"
    for locks in (cpu, gpu):
        fill_locks(locks)
    inner = linux / "software" / "Foo" / "1" / ".locks" / "x.lock"
    inner.mkdir(parents=True, exist_ok=True)
    outside = tree.path("outside")
    (outside / "software" / ".locks" / "y.lock").mkdir(parents=True, exist_ok=True)
    (linux / "accel").mkdir(parents=True, exist_ok=True)
    os.symlink(outside, linux / "accel" / "link")
    out = tree.clear(sw, prefix)
    assert out.returncode == 0, out.stderr
    for locks in (cpu, gpu):
        assert not (locks / "PyTorch_2.10.lock").exists(), f"{locks}: {out.stderr}"
        assert_aside_kept(locks)
    assert inner.is_dir()
    assert (outside / "software" / ".locks" / "y.lock").is_dir()


def test_shallow_paths_and_a_relative_squeue_are_refused(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    for bad in ("", "/a/b", "rel/a/b/c", "/a/../b/c"):
        out = tree.clear(bad)
        assert out.returncode == 78, f"{bad}: {out.stderr}"
    out = tree.clear(sw, Path("/a/b"))
    assert out.returncode == 78, out.stderr
    out = eb(
        "exec",
        "clear-locks",
        "--job-name",
        JOB,
        "--squeue",
        "squeue",
        env={"EASYBUILD_INSTALLPATH_SOFTWARE": str(sw), "SLURM_JOB_ID": None},
    )
    assert out.returncode == 78, out.stderr
    for args in (["--job-name", JOB], ["--squeue", "/usr/bin/squeue"]):
        out = eb(
            "exec",
            "clear-locks",
            *args,
            env={"EASYBUILD_INSTALLPATH_SOFTWARE": str(sw), "SLURM_JOB_ID": None},
        )
        assert out.returncode == 2, out.stderr


# ------------------------------------------------------------------ force-flags


def git_commit(directory: Path, email: str, args: list[str]) -> None:
    out = subprocess.run(
        [
            GIT,
            "-C",
            str(directory),
            "-c",
            "user.name=A",
            "-c",
            f"user.email={email}",
            "-c",
            "commit.gpgsign=false",
            *args,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert out.returncode == 0, out.stderr


class ForceRepo:
    def __init__(self, root: Path, email: str) -> None:
        self.root = root.resolve(strict=True)
        self.work = self.root / "work"
        self.work.mkdir(parents=True, exist_ok=True)
        git_commit(self.work, email, ["init", "-q"])
        self.listing = self.work / "Site-2026"
        self.listing.write_text("# list\nA-1.eb\nB-1.eb --force\n", encoding="utf-8")
        git_commit(self.work, email, ["add", "Site-2026"])
        git_commit(self.work, email, ["commit", "-q", "-m", "x"])
        self.listing.write_text("# list\nA-1.eb\nB-1.eb --force\nC-1.eb -f\n", encoding="utf-8")
        self.mail = self.root / "mail"
        self.sendmail = self.root / "sendmail"
        write_exec(
            self.sendmail,
            "#!/bin/sh\n"
            f"printf 'ARGV %s\\n' \"$*\" >> {sh_quote(self.mail)}\n"
            f"cat >> {sh_quote(self.mail)}\n",
        )


def run_force(repo: ForceRepo, sendmail: bool):
    args = ["exec", "force-flags", "--git", GIT, "--repo", str(repo.listing.parent)]
    if sendmail:
        args.extend(["--sendmail", str(repo.sendmail)])
    args.append(str(repo.listing))
    return eb(*args)


def test_a_committed_forced_line_reminds_its_author_and_an_uncommitted_one_does_not(
    tmp_path: Path,
) -> None:
    repo = ForceRepo(tmp_path, "a.b@example.org")
    out = run_force(repo, True)
    assert out.returncode == 0, out.stdout
    assert "Site-2026:3: B-1.eb --force" in out.stdout
    assert "by a.b@example.org" in out.stdout
    assert "reminder sent" in out.stdout
    assert "Site-2026:4: C-1.eb -f" in out.stdout
    assert "not committed yet: no reminder" in out.stdout
    mail = repo.mail.read_text(encoding="utf-8")
    assert mail.count("ARGV ") == 1, mail
    assert mail.startswith("ARGV -oi -- a.b@example.org\n"), mail
    assert "To: a.b@example.org\nSubject: Jenkins, warning\n" in mail
    assert "Line:   B-1.eb --force\n" in mail


def test_without_sendmail_the_lines_are_named_and_nothing_is_sent(tmp_path: Path) -> None:
    repo = ForceRepo(tmp_path, "a.b@example.org")
    out = run_force(repo, False)
    assert out.returncode == 0, out.stdout
    assert "by a.b@example.org" in out.stdout
    assert not repo.mail.exists()


def test_an_address_that_is_not_a_plain_mailbox_is_never_passed_to_sendmail(tmp_path: Path) -> None:
    repo = ForceRepo(tmp_path, "-oQ/x@example.org")
    out = run_force(repo, True)
    assert out.returncode == 1, out.stdout
    assert "not a plain mailbox: no reminder" in out.stdout
    assert not repo.mail.exists()


def test_programs_are_named_by_absolute_path_and_a_clean_list_says_so(tmp_path: Path) -> None:
    repo = ForceRepo(tmp_path, "a.b@example.org")
    out = eb(
        "exec",
        "force-flags",
        "--git",
        "git",
        "--repo",
        str(repo.root),
        str(repo.listing),
    )
    assert out.returncode == 2
    clean = repo.root / "clean"
    clean.write_text("A-1.eb\n", encoding="utf-8")
    out = eb(
        "exec",
        "force-flags",
        "--git",
        GIT,
        "--repo",
        str(repo.root),
        str(clean),
    )
    assert out.returncode == 0
    assert "no line forces a reinstall" in out.stdout


# ------------------------------------------------------------------ staged-prepare


def prepare_tree(root: Path, prepared_under_state: bool) -> dict[str, Path]:
    root = root.resolve(strict=True)
    stage = root / "gen" / "software"
    staged = stage / "Foo" / "1.0"
    (staged / "bin").mkdir(parents=True, exist_ok=True)
    (staged / "share").mkdir(parents=True, exist_ok=True)
    (staged / "bin" / "foo").write_text("x", encoding="utf-8")
    (staged / "share" / "doc").write_text("x", encoding="utf-8")
    os.chmod(staged / "bin" / "foo", 0o755)
    os.chmod(staged / "share" / "doc", 0o644)
    os.chmod(staged, 0o2755)
    fifo = staged / "share" / "pipe"
    os.mkfifo(fifo, 0o644)
    outside = root / "outside"
    outside.write_text("x", encoding="utf-8")
    os.chmod(outside, 0o644)
    os.symlink(outside, staged / "share" / "link")
    state = root / "state"
    if prepared_under_state:
        prepared = state / "runs" / "r1" / "modules" / "Foo" / "1.0.lua"
    else:
        prepared = root / "elsewhere" / "1.0.lua"
    prepared.parent.mkdir(parents=True, exist_ok=True)
    (state / "runs" / "r1").mkdir(parents=True, exist_ok=True)
    prepared.write_text("x", encoding="utf-8")
    os.chmod(prepared, 0o644)
    context = state / "runs" / "r1" / "prepare-context.json"
    context.write_text(
        json.dumps(
            {
                "run_id": "r1",
                "stage_software": str(stage),
                "state_root": str(state),
                "modules": [
                    {"rel": "Foo/1.0", "staged": str(staged), "prepared": str(prepared)}
                ],
            }
        ),
        encoding="utf-8",
    )
    return {
        "root": root,
        "staged": staged,
        "prepared": prepared,
        "outside": outside,
        "fifo": fifo,
        "context": context,
    }


def test_a_licensed_stage_closes_to_others_in_its_group(tmp_path: Path) -> None:
    tree = prepare_tree(tmp_path, True)
    gid = os.getegid()
    out = eb("exec", "staged-prepare", "--gid", str(gid), str(tree["context"]))
    assert out.returncode == 0, out.stderr
    assert f"group {gid}, no access for others, on 7 paths" in out.stdout
    assert mode_of(tree["staged"]) == 0o2750
    assert mode_of(tree["staged"] / "bin") == 0o750
    assert mode_of(tree["staged"] / "bin" / "foo") == 0o750
    assert mode_of(tree["staged"] / "share" / "doc") == 0o640
    assert mode_of(tree["fifo"]) == 0o640
    assert mode_of(tree["prepared"]) == 0o640
    for path in (tree["staged"], tree["staged"] / "bin" / "foo", tree["prepared"]):
        assert path.stat().st_gid == gid
    assert mode_of(tree["outside"]) == 0o644
    assert (tree["staged"] / "share" / "link").is_symlink()


def test_without_a_group_nothing_changes(tmp_path: Path) -> None:
    tree = prepare_tree(tmp_path, True)
    out = eb("exec", "staged-prepare", str(tree["context"]))
    assert out.returncode == 0
    assert "no licence group" in out.stdout
    assert mode_of(tree["staged"] / "share" / "doc") == 0o644
    assert mode_of(tree["prepared"]) == 0o644


def test_a_path_outside_the_runs_trees_is_refused_before_anything_changes(tmp_path: Path) -> None:
    tree = prepare_tree(tmp_path, False)
    out = eb("exec", "staged-prepare", "--gid", str(os.getegid()), str(tree["context"]))
    assert out.returncode == 1
    assert "outside the run's trees" in out.stderr
    assert "elsewhere/1.0.lua" in out.stderr
    assert mode_of(tree["staged"] / "share" / "doc") == 0o644
    assert mode_of(tree["prepared"]) == 0o644
    assert (tree["root"] / "elsewhere").exists()


# ------------------------------------------------------------------ update-checkout


def git_checkout(directory: Path, args: list[str]) -> str:
    out = subprocess.run(
        [
            GIT,
            "-C",
            str(directory),
            "-c",
            "user.name=A",
            "-c",
            "user.email=a@example.org",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "init.defaultBranch=main",
            *args,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert out.returncode == 0, out.stderr
    return out.stdout.strip()


class Checkouts:
    def __init__(self, root: Path) -> None:
        self.root = root.resolve(strict=True)
        origin = self.root / "origin.git"
        origin.mkdir(parents=True, exist_ok=True)
        git_checkout(origin, ["init", "-q", "--bare"])
        self.author = self.root / "author"
        self.author.mkdir(parents=True, exist_ok=True)
        git_checkout(self.author, ["init", "-q"])
        (self.author / "a" / "abc").mkdir(parents=True, exist_ok=True)
        (self.author / "a" / "abc" / "abc-1.eb").write_text("x", encoding="utf-8")
        (self.author / "a" / "abc" / "run.sh").write_text("x", encoding="utf-8")
        os.chmod(self.author / "a" / "abc" / "run.sh", 0o750)
        (self.author / "jenkins").mkdir(parents=True, exist_ok=True)
        (self.author / "jenkins" / "site.toml").write_text("x", encoding="utf-8")
        git_checkout(self.author, ["add", "."])
        git_checkout(self.author, ["commit", "-q", "-m", "one"])
        git_checkout(self.author, ["remote", "add", "origin", str(origin)])
        git_checkout(self.author, ["push", "-q", "-u", "origin", "main"])
        self.clone = self.root / "clone"
        git_checkout(self.root, ["clone", "-q", "--depth", "1", str(origin), "clone"])
        (self.author / "a" / "abc" / "abc-2.eb").write_text("x", encoding="utf-8")
        git_checkout(self.author, ["add", "."])
        git_checkout(self.author, ["commit", "-q", "-m", "two"])
        git_checkout(self.author, ["push", "-q"])


def run_update(repo: Path, modes: str):
    out = eb(
        "exec",
        "update-checkout",
        "--git",
        GIT,
        "--branch",
        "main",
        "--modes",
        modes,
        "--repo",
        str(repo),
    )
    return out.returncode, out.stdout + out.stderr


def test_a_shallow_clone_moves_to_its_remote_branch_and_recipes_open_while_the_rest_closes(
    tmp_path: Path,
) -> None:
    repos = Checkouts(tmp_path)
    outside = repos.root / "outside"
    outside.write_text("x", encoding="utf-8")
    os.chmod(outside, 0o600)
    os.symlink(outside, repos.clone / "a" / "link")
    os.chmod(repos.clone / "a" / "abc" / "abc-1.eb", 0o600)
    os.chmod(repos.clone / "jenkins" / "site.toml", 0o664)
    os.chmod(repos.clone / "jenkins", 0o2775)
    code, text = run_update(repos.clone, "easyconfigs")
    assert code == 0, text
    assert git_checkout(repos.clone, ["rev-parse", "HEAD"]) == git_checkout(
        repos.author, ["rev-parse", "HEAD"]
    )
    assert (repos.clone / "a" / "abc" / "abc-2.eb").exists()
    assert mode_of(repos.clone / "a" / "abc" / "abc-1.eb") == 0o644
    assert mode_of(repos.clone / "a" / "abc" / "run.sh") & 0o077 == 0o055
    assert mode_of(repos.clone / "a" / "abc") & 0o077 == 0o055
    assert mode_of(repos.clone / "jenkins") == 0o2700
    assert mode_of(repos.clone / "jenkins" / "site.toml") == 0o600
    assert mode_of(outside) == 0o600
    assert "paths left as they were" in text


def test_easyblocks_entries_gain_read_without_descending(tmp_path: Path) -> None:
    repos = Checkouts(tmp_path)
    os.chmod(repos.clone / "jenkins", 0o700)
    os.chmod(repos.clone / "jenkins" / "site.toml", 0o600)
    code, text = run_update(repos.clone, "easyblocks")
    assert code == 0, text
    assert mode_of(repos.clone / "jenkins") == 0o744
    assert mode_of(repos.clone / "jenkins" / "site.toml") == 0o600


def test_a_local_change_the_update_would_overwrite_stops_it_before_any_mode_changes(
    tmp_path: Path,
) -> None:
    repos = Checkouts(tmp_path)
    git_checkout(repos.author, ["rm", "-q", "a/abc/abc-1.eb"])
    git_checkout(repos.author, ["commit", "-q", "-m", "three"])
    git_checkout(repos.author, ["push", "-q"])
    (repos.clone / "a" / "abc" / "abc-1.eb").write_text("local", encoding="utf-8")
    os.chmod(repos.clone / "jenkins" / "site.toml", 0o664)
    code, text = run_update(repos.clone, "easyconfigs")
    assert code == 1, text
    assert (repos.clone / "a" / "abc" / "abc-1.eb").read_text(encoding="utf-8") == "local"
    assert mode_of(repos.clone / "jenkins" / "site.toml") == 0o664


def test_relative_paths_and_option_like_branches_are_refused(tmp_path: Path) -> None:
    repos = Checkouts(tmp_path)
    out = eb(
        "exec",
        "update-checkout",
        "--git",
        "git",
        "--modes",
        "easyblocks",
        "--repo",
        str(repos.clone),
    )
    assert out.returncode == 2
    out = eb(
        "exec",
        "update-checkout",
        "--git",
        GIT,
        "--modes",
        "easyblocks",
        "--branch=-x",
        "--repo",
        str(repos.clone),
    )
    assert out.returncode == 2


# ------------------------------------------------------------------ easyblocks pins


def git_pins(directory: Path, args: list[str]) -> str:
    env = os.environ.copy()
    env.update(
        {
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "t",
            "GIT_AUTHOR_EMAIL": "t@example.org",
            "GIT_COMMITTER_NAME": "t",
            "GIT_COMMITTER_EMAIL": "t@example.org",
        }
    )
    out = subprocess.run(
        [GIT, "-C", str(directory), *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert out.returncode == 0, f"git {args}: {out.stderr}"
    return out.stdout.strip()


def write_rel(directory: Path, rel: str, text: str) -> None:
    path = directory / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_upstream(directory: Path) -> str:
    directory.mkdir(parents=True, exist_ok=True)
    git_pins(directory, ["init", "-q", "-b", "main"])
    git_pins(directory, ["config", "uploadpack.allowAnySHA1InWant", "true"])
    git_pins(directory, ["config", "uploadpack.allowFilter", "true"])
    write_rel(directory, "easybuild/easyblocks/x/x.py", "old\n")
    write_rel(directory, "easybuild/easyblocks/z/z.py", "gone\n")
    git_pins(directory, ["add", "-A"])
    git_pins(directory, ["commit", "-q", "-m", "base"])
    write_rel(directory, "easybuild/easyblocks/x/x.py", "new\n")
    write_rel(directory, "easybuild/easyblocks/y/y.py", "added\n")
    write_rel(directory, "README", "not an easyblock\n")
    (directory / "easybuild/easyblocks/z/z.py").unlink()
    git_pins(directory, ["add", "-A"])
    git_pins(directory, ["commit", "-q", "-m", "pinned"])
    return git_pins(directory, ["rev-parse", "HEAD"])


def include_token(calls: str) -> str:
    for line in calls.splitlines():
        for word in line.split():
            if word.startswith("--include-easyblocks="):
                return word
    raise AssertionError(calls)


def test_a_pinned_commit_builds_with_the_easyblocks_it_changes(tmp_path: Path) -> None:
    upstream = tmp_path / "upstream"
    pin = make_upstream(upstream)
    root = tmp_path / "site"
    root.mkdir(parents=True, exist_ok=True)
    cache = root / "pins"
    url = "file://" + str(upstream.resolve(strict=True))
    site = SiteFixture.create(
        root,
        "\n[easyblocks_pins]\n"
        f'cache = "{cache}"\n'
        f'url = "{url}"\n'
        f'git = "{GIT}"\n'
        "timeout_seconds = 60\n",
    )
    listing = f"X-1.eb {PIN_OPTION}={pin} --include-easyblocks=/site/own.py\nY-1.eb\n"

    def run_list(text: str):
        calls = site.root / "eb.calls"
        if calls.exists():
            calls.unlink()
        return site.run(
            "cpu",
            "20260101_000000",
            text,
            env={"STUB_EB_INSTALL": "1"},
            timeout=120,
        )

    first = run_list(listing)
    assert first.returncode == 0, first.stderr
    token = include_token(site.calls("eb"))
    files = token.split("=", 1)[1].split(",")
    assert len(files) == 3, files
    assert files[0].endswith(f"/files/{pin}/easybuild/easyblocks/x/x.py"), files
    assert files[1].endswith(f"/files/{pin}/easybuild/easyblocks/y/y.py"), files
    assert files[2] == "/site/own.py"
    assert Path(files[0]).read_text(encoding="utf-8") == "new\n"
    assert mode_of(Path(files[0])) & 0o777 == 0o444
    assert PIN_OPTION not in site.calls("eb")
    assert any("Y-1.eb" in line.split() for line in site.calls("eb").splitlines())

    again = run_list(listing)
    assert again.returncode == 0, again.stderr
    assert include_token(site.calls("eb")) == token

    os.chmod(files[0], 0o644)
    Path(files[0]).write_text("tampered\n", encoding="utf-8")
    refused = run_list(listing)
    assert refused.returncode == 78, refused.stderr
    assert "other content" in refused.stderr
    assert Path(files[0]).read_text(encoding="utf-8") == "tampered\n"

    gone = run_list(f"X-1.eb {PIN_OPTION}={'0' * 40}\n")
    assert gone.returncode != 0, gone.stderr

"""EB_STACK_REAL-gated black-box tests.

Ports the Rust parity oracle tests that run only when ``EB_STACK_REAL`` names
an unmodified ``eb-stack`` binary: audit, from-commit, gap, OOM preflight,
sharded run/resume, retry-list classification, and stack checks.
"""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from helpers import REPO_ROOT, run_bin, write_exec

FIXTURES = REPO_ROOT / "tests" / "fixtures"
REAL_TIMEOUT = 180.0

EB_INSTALL_STUB = r"""#!/bin/sh
D="${STUB_DIR:?}"
case " $* " in *" --fetch "*) exit 0;; esac
echo "$*" >> "$D/eb.calls"
stem=$(basename "$1" .eb)
name=${stem%%-[0-9]*}
ver=${stem#"$name"-}
dir="${EASYBUILD_INSTALLPATH:?}/modules/all/$name"
mkdir -p "$dir"
printf 'help([[%s]])\n' "$stem" > "$dir/$ver.lua"
exit 0
"""

RECIPES = (
    ("Foo", "1.0", ""),
    ("Bar", "2.0", "dependencies = [('Foo', '1.0')]\n"),
    ("Baz", "3.0", ""),
)

TIMEOUT_LOG = """\
== FAILED: the command timed out before the build finished
"""

COMPILE_LOG = """\
== FAILED: Installation ended unsuccessfully: build failed (first 300 chars): cmd "make -j 16" exited with exit code 2
src/fft.c:12:5: error: 'plan' undeclared (first use in this function)
"""


def _eb_stack() -> Path:
    return Path(os.environ["EB_STACK_REAL"]).resolve()


def _git(repo: Path, args: list[str]) -> str:
    result = subprocess.run(
        [
            "git",
            "-C",
            os.fspath(repo),
            "-c",
            "user.name=Rohit Goswami",
            "-c",
            "user.email=rgoswami@ieee.org",
            *args,
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, f"git {args} in {repo}: {result.stderr}"
    return result.stdout.strip()


def _write(repo: Path, rel: str, text: str) -> None:
    path = repo / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def _commit_all(repo: Path, message: str) -> str:
    _git(repo, ["add", "."])
    _git(repo, ["commit", "-m", message])
    return _git(repo, ["rev-parse", "HEAD"])


def _site_paths(root: Path, *, name: str, bin_path: Path, extra: str = "") -> str:
    return f"""schema_version = 1
kind = "site"
[site]
name = {json.dumps(name)}
[site.tools.eb_stack]
bin = {json.dumps(str(bin_path))}
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = {json.dumps(str(root / "scratch"))}
tmp = {json.dumps(str(root / "tmp"))}
build_path = {json.dumps(str(root / "build"))}
install_root = {json.dumps(str(root / "install"))}
log_root = {json.dumps(str(root / "logs"))}
[modules]
init = []
{extra}"""


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_e2e_runs_when_enabled(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    modules = tmp_path / "eessi/modules/all/Foo"
    install = tmp_path / "eessi/software/Foo/1.0-GCCcore-13.2.0/easybuild"
    modules.mkdir(parents=True)
    install.mkdir(parents=True)
    (install / "Foo-1.0-GCCcore-13.2.0.eb").write_text(
        "easyblock = 'ConfigureMake'\n"
        "name = 'Foo'\n"
        "version = '1.0'\n"
        "toolchain = {'name': 'GCCcore', 'version': '13.2.0'}\n"
        "homepage = 'https://example.invalid'\n"
        "description = 'fixture'\n",
        encoding="utf-8",
    )
    software = tmp_path / "eessi/software/Foo/1.0-GCCcore-13.2.0"
    (modules / "1.0-GCCcore-13.2.0.lua").write_text(
        f'help([==[Foo]==])\nlocal root = "{software}"\n',
        encoding="utf-8",
    )
    site = tmp_path / "site.toml"
    site.write_text(
        _site_paths(tmp_path, name="audit-e2e", bin_path=eb_stack),
        encoding="utf-8",
    )
    findings = tmp_path / "findings.csv"
    findings.write_text(
        "severity,vuln_id,package,used_in\n"
        "high,CVE-2026-0001,foo,Foo/1.0-GCCcore-13.2.0\n",
        encoding="utf-8",
    )
    out = tmp_path / "audit"
    result = run_bin(
        "eb-pipeline",
        [
            "audit",
            "--site",
            site,
            "--target",
            "cpu",
            "--findings",
            findings,
            "--out-dir",
            out,
        ],
        env={
            "EESSI_VERSION": "2026.06",
            "EESSI_SOFTWARE_SUBDIR": "x86_64/generic",
            "EESSI_MODULEPATH": str(tmp_path / "eessi/modules/all"),
        },
        timeout=REAL_TIMEOUT,
    )
    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_reports_a_released_pin(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    bin_dir = tmp_path / "real-bin"
    bin_dir.mkdir()
    (bin_dir / "eb-stack").symlink_to(eb_stack)
    easyconfigs = tmp_path / "easyconfigs"
    easyconfigs.mkdir()
    _git(easyconfigs, ["init", "-b", "main"])
    _write(easyconfigs, "README", "root\n")
    _commit_all(easyconfigs, "root")
    _git(easyconfigs, ["tag", "easybuild-easyconfigs-v5.0.0"])
    _write(easyconfigs, "easybuild/easyconfigs/f/Foo/Foo-1.0.eb", "one\n")
    commit = _commit_all(easyconfigs, "add Foo")
    _git(easyconfigs, ["tag", "easybuild-easyconfigs-v5.4.0"])
    build_list = tmp_path / "20261011-eb-5.4.0-UCX.yml"
    build_list.write_text(
        f"easyconfigs:\n  - Foo-1.0.eb:\n      options:\n        from-commit: {commit}\n",
        encoding="utf-8",
    )
    result = run_bin(
        "eb-pipeline",
        [
            "check",
            "--list",
            build_list,
            "--check-from-commit",
            "--easyconfigs-repo",
            easyconfigs,
        ],
        env={"PATH": f"{bin_dir}:{eb_stack.parent}:{os.environ.get('PATH', '')}"},
        timeout=REAL_TIMEOUT,
    )
    text = (
        f"eb_stack={eb_stack}\nlist={build_list}\neasyconfigs_repo={easyconfigs}\n"
        f"exit: {result.returncode}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}\n"
    )
    (tmp_path / "real-from-commit.log").write_text(text, encoding="utf-8")
    assert result.returncode == 1, text
    assert "from-commit failed" in result.stderr, text


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_writes_gap_and_shadow_reports(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    local_modules = tmp_path / "local/modules/all/Local"
    base_modules = tmp_path / "base/modules/all/Base"
    easyconfigs = tmp_path / "easyconfigs/l/Local"
    local_modules.mkdir(parents=True)
    base_modules.mkdir(parents=True)
    easyconfigs.mkdir(parents=True)
    (local_modules / "1.0-GCCcore-15.2.0.lua").write_text(
        "help([==[Local]==])\n",
        encoding="utf-8",
    )
    (base_modules / "2.0-GCCcore-15.2.0.lua").write_text(
        "help([==[Base]==])\n",
        encoding="utf-8",
    )
    (easyconfigs / "Local-1.0-GCCcore-15.2.0.eb").write_text(
        "easyblock = 'ConfigureMake'\n"
        "name = 'Local'\n"
        "version = '1.0'\n"
        "homepage = 'https://example.invalid'\n"
        "description = 'fixture'\n"
        "toolchain = {'name': 'GCCcore', 'version': '15.2.0'}\n",
        encoding="utf-8",
    )
    site = tmp_path / "site.toml"
    site.write_text(
        f"""schema_version = 1
kind = "site"
[site]
name = "gap-real"
[site.tools.eb_stack]
bin = {json.dumps(str(eb_stack))}
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
modules_root = {json.dumps(str(tmp_path / "local/modules"))}
[filesystems]
scratch = {json.dumps(str(tmp_path / "scratch"))}
tmp = {json.dumps(str(tmp_path / "tmp"))}
build_path = {json.dumps(str(tmp_path / "build"))}
install_root = {json.dumps(str(tmp_path / "install"))}
log_root = {json.dumps(str(tmp_path / "logs"))}
[modules]
init = []
[shards]
enabled = false
easyconfigs = [{json.dumps(str(tmp_path / "easyconfigs"))}]
installed_modules_dirs = [{json.dumps(str(tmp_path / "base/modules/all"))}]
""",
        encoding="utf-8",
    )
    report = tmp_path / "report"
    result = run_bin(
        "eb-pipeline",
        [
            "check",
            "--site",
            site,
            "--gap-out",
            report,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        timeout=REAL_TIMEOUT,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.startswith("site=1 "), result.stdout
    for name in ("gap.tsv", "roots.txt", "version-change.tsv", "shadow.json"):
        assert (report / name).is_file(), f"missing {name}"
    shadow = json.loads((report / "shadow.json").read_text(encoding="utf-8"))
    assert shadow["hits"] == []


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_refuses_a_known_oom_before_easybuild(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    site = tmp_path / "site.toml"
    site.write_text(
        _site_paths(tmp_path, name="test", bin_path=eb_stack),
        encoding="utf-8",
    )
    build_list = tmp_path / "known-oom.yml"
    # The known-OOM easyconfig name is the contract; the checked-in easystack
    # fixtures name different packages and are not this preflight input.
    build_list.write_text(
        "easyconfigs:\n  - libxc-7.0.0-GCC-15.2.0.eb\n",
        encoding="utf-8",
    )
    result_path = tmp_path / "result.json"
    result = run_bin(
        "eb-pipeline",
        [
            "run",
            "--site",
            site,
            "--list",
            build_list,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "real-eb-stack",
            "--log-stamp",
            "20260101_000000",
            "--oom-preflight",
            "--node",
            "16:32768:x86_64/amd/zen4",
            "--result",
            result_path,
        ],
        timeout=REAL_TIMEOUT,
    )
    assert result.returncode == 78, result.stderr
    value = json.loads(result_path.read_text(encoding="utf-8"))
    assert value["counts"]["skipped"] == 1
    assert "build skipped" in value["message"]


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_shards_admits_and_resumes_a_run(tmp_path: Path) -> None:
    check_sharded_run_and_resume(tmp_path, _eb_stack(), static=True)


def check_sharded_run_and_resume(tmp_path: Path, eb_stack: Path, *, static: bool) -> None:
    # A static run admits both units. With schedule.json the automatic
    # scheduler admits one node to pull the same three builds.
    mode = ["--static"] if static else []
    stubs = tmp_path / "stubs"
    stubs.mkdir()
    write_exec(stubs / "eb", EB_INSTALL_STUB)
    # stack admit --live-jobs-user asks squeue for ID:NAME; a skipped prefix stays out.
    write_exec(
        stubs / "squeue",
        "#!/bin/sh\nprintf '%s\\n' 4411:eb-pipeline 4500:rfm_check\n",
    )
    (tmp_path / "quota.json").write_text(
        '{"inodes_available": 5000000}\n', encoding="utf-8"
    )
    lines: list[str] = []
    for name, version, extra in RECIPES:
        recipe_dir = tmp_path / "easyconfigs" / name[0].lower() / name
        recipe_dir.mkdir(parents=True)
        filename = f"{name}-{version}-GCCcore-13.2.0.eb"
        (recipe_dir / filename).write_text(
            "easyblock = 'ConfigureMake'\n"
            f"name = '{name}'\n"
            f"version = '{version}'\n"
            "homepage = 'https://example.invalid'\n"
            "description = 'fixture'\n"
            "toolchain = {'name': 'GCCcore', 'version': '13.2.0'}\n"
            f"{extra}",
            encoding="utf-8",
        )
        lines.append(filename)
    build_list = tmp_path / "list.txt"
    build_list.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")
    site = tmp_path / "site.toml"
    site.write_text(
        r"""schema_version = 1
kind = "site"
[site]
name = "example"
[site.tools.eb_stack]
bin = "@BIN@"
[scheduler]
kind = "local"
squeue = "@ROOT@/stubs/squeue"
[[targets]]
name = "cpu"
[filesystems]
scratch = "@ROOT@/scratch"
tmp = "@ROOT@/tmp"
build_path = "@ROOT@/build"
install_root = "@ROOT@/install"
log_root = "@ROOT@/logs"
[modules]
init = []
[shards]
count = 2
easyconfigs = ["@ROOT@/easyconfigs"]
[admission]
quota_json = "@ROOT@/quota.json"
live_jobs_user = "builder"
live_jobs_skip = ["rfm_"]
lock = "@ROOT@/admission.lock"
reservations = "@ROOT@/res"
default_footprint = 60000
[resume]
enabled = true
easyconfigs = ["@ROOT@/easyconfigs"]
""".replace("@ROOT@", tmp_path.as_posix()).replace("@BIN@", eb_stack.as_posix()),
        encoding="utf-8",
    )

    def run(run_id: str, extra: list[str]) -> tuple[int, str, dict]:
        result_path = tmp_path / f"{run_id}.json"
        result = run_bin(
            "eb-pipeline",
            [
                "run",
                "--site",
                site,
                "--list",
                build_list,
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--run-id",
                run_id,
                "--result",
                result_path,
                *mode,
                *extra,
            ],
            env={
                "PATH": f"{stubs}:{os.environ.get('PATH', '')}",
                "STUB_DIR": str(stubs),
                "SLURM_JOB_ID": "4411",
            },
            timeout=REAL_TIMEOUT,
        )
        value = json.loads(result_path.read_text(encoding="utf-8")) if result_path.is_file() else {}
        return result.returncode, result.stderr, value

    def eb_calls() -> int:
        calls = stubs / "eb.calls"
        if not calls.exists():
            return 0
        return len(calls.read_text(encoding="utf-8").splitlines())

    code, stderr, first = run("first", [])
    assert code == 0, stderr
    assert first["counts"]["success"] == 3, first
    assert first["sharded"] is True, first
    admission = first["admission"]
    if static:
        assert len(admission) == 2, first
    else:
        assert len(admission) == 1, first
        assert admission[0]["unit"] == "pull", first
    for record in admission:
        assert record["outcome"] == "admitted", record
        verdict = json.loads(record["last_json"])
        assert verdict["admitted"] is True, verdict
        assert verdict["job"] == "4411", verdict
    assert eb_calls() == 3
    reservations = [
        path.name
        for path in (tmp_path / "res").iterdir()
        if path.name.endswith(".json")
    ]
    assert reservations == []

    code, stderr, second = run("second", ["--resume-result", str(tmp_path / "first.json")])
    assert code == 0, stderr
    assert stderr.count("resumed; outputs still present") == 3, stderr
    assert second["counts"]["skipped"] == 3, second
    assert second["input_digest"] == first["input_digest"], second
    assert len(first["input_digest"]) == 64, first
    assert eb_calls() == 3


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_classifies_and_drops_a_predicted_oom(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "eb-stack").symlink_to(eb_stack)
    logs = (
        ("libxc-7.0.0-GCC-15.2.0.eb", "slurm-11.out", TIMEOUT_LOG),
        ("NoEstimate-1.0.0-GCC-15.2.0.eb", "slurm-12.out", TIMEOUT_LOG),
        ("CompileMe-1.0.0-GCC-15.2.0.eb", "slurm-13.out", COMPILE_LOG),
    )
    list_lines: list[str] = []
    result_lines: list[dict[str, str]] = []
    for name, filename, text in logs:
        log = tmp_path / filename
        log.write_text(text, encoding="utf-8")
        list_lines.append(f"{name} --robot\n")
        result_lines.append({"easyconfig": name, "status": "failed", "log": str(log)})
    build_list = tmp_path / "build.list"
    result_path = tmp_path / "result.json"
    build_list.write_text("".join(list_lines), encoding="utf-8")
    result_path.write_text(
        json.dumps({"kind": "result", "exit_code": 1, "lines": result_lines}),
        encoding="utf-8",
    )

    def run(extra: list[str]) -> subprocess.CompletedProcess[str]:
        return run_bin(
            "eb-retry-list",
            ["--result", result_path, "--list", build_list, *extra],
            env={"PATH": str(bin_dir)},
            timeout=REAL_TIMEOUT,
        )

    classified = run(["--classify"])
    assert classified.returncode == 0, classified.stderr
    assert classified.stdout == (
        "libxc-7.0.0-GCC-15.2.0.eb --robot\n"
        "NoEstimate-1.0.0-GCC-15.2.0.eb --robot\n"
    )

    compile_only = run(["--classify", "--class", "compile"])
    assert compile_only.returncode == 0, compile_only.stderr
    assert compile_only.stdout == "CompileMe-1.0.0-GCC-15.2.0.eb --robot\n"

    dropped = run(
        [
            "--classify",
            "--class",
            "timeout",
            "--node",
            "16:32768:x86_64/amd/zen4",
            "--arch",
            "x86_64/amd/zen4",
            "--drop-oom",
        ]
    )
    assert dropped.returncode == 0, f"stdout={dropped.stdout}\nstderr={dropped.stderr}"
    assert "libxc-7.0.0-GCC-15.2.0.eb may run out of memory" in dropped.stderr, dropped.stderr
    assert dropped.stdout == "NoEstimate-1.0.0-GCC-15.2.0.eb --robot\n"


@pytest.mark.skipif(not os.environ.get("EB_STACK_REAL"), reason="EB_STACK_REAL not set")
def test_real_eb_stack_generation_check_passes_before_a_run(tmp_path: Path) -> None:
    eb_stack = _eb_stack()
    baseline = tmp_path / "baseline.lock.json"
    baseline.write_text(
        """{
  "schema_version": 1,
  "toolchain": {"name": "foss", "version": "2026.1"},
  "generation_label": "foss-2026.1",
  "packages": [],
  "solver": {
    "engine": "resolvo",
    "engine_version": "test",
    "timestamp": "2026-11-01T00:00:00Z",
    "criteria": []
  }
}
""",
        encoding="utf-8",
    )
    site = tmp_path / "site.toml"
    site.write_text(
        _site_paths(tmp_path, name="test", bin_path=eb_stack)
        + f"""
[sbom]
enabled = false
lock = {json.dumps(str(baseline))}
""",
        encoding="utf-8",
    )
    easystack = tmp_path / "eessi-2026.06-eb-5.4.1-2026.1.yml"
    # One easyconfig from the recorded easystack fixture, which is the
    # generation this check compares with the baseline lock.
    fixture_names = [
        line.strip().removeprefix("- ").split(":")[0]
        for line in (FIXTURES / "eb-stack" / "stack-easystack.yml").read_text(
            encoding="utf-8"
        ).splitlines()
        if line.strip().startswith("- ")
    ]
    assert "Autoconf-2.72-GCCcore-15.2.0.eb" in fixture_names
    easystack.write_text(
        "easyconfigs:\n  - Autoconf-2.72-GCCcore-15.2.0.eb\n",
        encoding="utf-8",
    )
    generation = run_bin(
        "eb-pipeline",
        [
            "check",
            "--site",
            site,
            "--list",
            easystack,
            "--stack-checks",
            "generation",
        ],
        timeout=REAL_TIMEOUT,
    )
    assert generation.returncode == 0, generation.stdout + "\n" + generation.stderr

    build_list = tmp_path / "site.list"
    build_list.write_text("zlib-1.3.1-GCCcore-15.2.0.eb\n", encoding="utf-8")
    provided = run_bin(
        "eb-pipeline",
        [
            "check",
            "--site",
            site,
            "--list",
            build_list,
            "--stack-checks",
            "provided",
        ],
        timeout=REAL_TIMEOUT,
    )
    assert provided.returncode == 0, provided.stdout + "\n" + provided.stderr

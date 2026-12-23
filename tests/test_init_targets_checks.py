"""Black-box CLI behavioral contracts for eb-pipeline init, targets, env
overrides, --stack-checks, --check-from-commit, and --gap-out/--shadow.

Ports the full behavioral contracts of:
- tests/init_and_env.rs
- tests/targets.rs
- tests/stack_checks.rs
- tests/from_commit_check.rs
- tests/gap.rs
"""

from __future__ import annotations

import json
import os
import subprocess
import tomllib
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path

import pytest

from helpers import (
    REPO_ROOT,
    SiteFixture,
    closed_stdout_fd,
    run_bin,
    run_bin_bytes,
    write_exec,
)

# =============================================================================
# Shared constants and helpers
# =============================================================================

TEMPLATES: tuple[str, ...] = ("workstation", "small-cluster", "eessi-site")
TEMPLATE_DIR: Path = REPO_ROOT / "templates"

TEMPLATE_SUMMARIES: dict[str, str] = {
    "workstation": (
        "One machine, no scheduler: every phase runs on this host; "
        "no EESSI, quota or licences"
    ),
    "small-cluster": "Slurm, one CPU target; no EESSI, inode quota or licences",
    "eessi-site": (
        "Slurm, CPU and GPU targets on an EESSI site layer, "
        "with quota, caches and licences"
    ),
}

EB_STACK_GAP: str = r"""#!/bin/sh
echo "$*" >> "$STUB_DIR/gap.calls"
case "$1 $2" in
  "stack gap")
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--out-dir" ]; then out=$2; shift; fi
      shift
    done
    mkdir -p "$out"
    printf 'route\tname\nrecipe\tLocal\n' > "$out/gap.tsv"
    printf 'Local-1.0-GCCcore-15.2.0.eb\n' > "$out/roots.txt"
    echo "gap warning" >&2
    if [ -n "${STUB_GAP_LARGE_OUTPUT:-}" ]; then
      dd if=/dev/zero bs=65536 count=2 2>/dev/null | tr '\0' x
    fi
    echo "site=1 in-stack=0 filtered=0 open-layer=0 recipe=1 open-easyconfigs=0 no-recipe=0 excluded=0 out=$out"
    exit "${STUB_GAP_EXIT:-0}"
    ;;
  "stack shadow")
    printf '{"hits":[],"recipes":1,"base_names":2,"same":0,"different":0,"unversioned":0}\n'
    echo "shadow warning" >&2
    [ -n "${STUB_SHADOW_SIGNAL:-}" ] && kill "-$STUB_SHADOW_SIGNAL" "$$"
    exit "${STUB_SHADOW_EXIT:-0}"
    ;;
esac
exit 2
"""


def _template_path(name: str) -> Path:
    return TEMPLATE_DIR / f"{name}.toml"


def _target_names(path: Path) -> list[str]:
    """Read [[targets]] names directly from a site TOML file without eb-pipeline."""
    parsed = tomllib.loads(path.read_text(encoding="utf-8"))
    return [entry["name"] for entry in parsed["targets"]]


def _deny_from_env() -> list[str]:
    raw = os.environ.get("EB_PIPELINE_LINT_DENY", "")
    return [part.strip() for part in raw.split(",") if part.strip()]


def _run_clean(
    args: Sequence[str | os.PathLike[str]],
    *,
    env: Mapping[str, str | None] | None = None,
    cwd: Path | str | None = None,
) -> subprocess.CompletedProcess[str]:
    """Invoke eb-pipeline with host EESSI_* and EB_PIPELINE_* variables stripped."""
    return run_bin(
        "eb-pipeline",
        args,
        env=env,
        cwd=cwd,
        strip_eessi=True,
        strip_pipeline_vars=True,
    )


def _site_env(
    site: SiteFixture,
    extra: Mapping[str, str | None] | None = None,
) -> dict[str, str | None]:
    merged: dict[str, str | None] = {
        "PATH": f"{site.stubs}{os.pathsep}{os.environ.get('PATH', '')}",
        "STUB_DIR": str(site.root),
    }
    if extra:
        merged.update(extra)
    return merged


def _run_site(
    site: SiteFixture,
    args: Sequence[str | os.PathLike[str]],
    *,
    env: Mapping[str, str | None] | None = None,
    cwd: Path | str | None = None,
) -> subprocess.CompletedProcess[str]:
    """Invoke eb-pipeline with site stubs first on PATH and clean pipeline env."""
    return _run_clean(args, env=_site_env(site, env), cwd=cwd)


def _run_closed_stdout(
    args: Sequence[str | os.PathLike[str]],
    *,
    env: Mapping[str, str | None] | None = None,
    cwd: Path | str | None = None,
) -> subprocess.CompletedProcess[bytes]:
    fd = closed_stdout_fd()
    try:
        return run_bin_bytes(
            "eb-pipeline",
            args,
            env=env,
            cwd=cwd,
            stdout=fd,
            stderr=subprocess.PIPE,
        )
    finally:
        os.close(fd)


def _stack_checks_site(site_factory: Callable[[str], SiteFixture]) -> SiteFixture:
    """Create the site layout shared by the --stack-checks tests."""
    site = site_factory(
        """
[shards]
enabled = false
easyconfigs = ["/robot/easyconfigs"]
[sbom]
enabled = false
lock = "/locks/baseline.json"
"""
    )
    text = (
        site.site.read_text(encoding="utf-8")
        .replace(
            'name = "cpu"',
            'name = "cpu"\ncpu_target = "x86_64/amd/zen4"',
            1,
        )
        .replace(
            "[filesystems]",
            (
                "[filesystems]\n"
                f'source_paths = ["{site.root}/sources/{{target}}"]\n'
                'configs_repo = "/repos/easyconfigs"'
            ),
            1,
        )
        .replace(
            'kind = "local"',
            'kind = "slurm"\nlaunch = "/bin/false"',
            1,
        )
    )
    site.site.write_text(text, encoding="utf-8")
    return site


def _gap_site(site_factory: Callable[[str], SiteFixture]) -> SiteFixture:
    """Create the site layout and stub eb-stack shared by the --gap-out tests."""
    site = site_factory(
        """
[shards]
enabled = false
easyconfigs = ["/recipes/local"]
installed_modules_dirs = ["/base/cpu"]
installed_modules_dirs_from_env = ["GAP_BASE"]
[watch]
enabled = false
modules_dirs = ["/base/cpu", "/base/gpu"]
easyconfigs = ["/recipes/local", "/recipes/extra"]
"""
    )
    write_exec(site.stubs / "eb-stack", EB_STACK_GAP)
    text = (
        site.site.read_text(encoding="utf-8")
        .replace(
            'name = "cpu"',
            'name = "cpu"\nmodules_root = "/local/cpu/modules"',
            1,
        )
        .replace(
            'name = "gpu"',
            'name = "gpu"\nmodules_root = "/local/gpu/modules"',
            1,
        )
    )
    site.site.write_text(text, encoding="utf-8")
    return site


# =============================================================================
# Section 1: init, help/version streams, and environment overrides (init_and_env.rs)
# =============================================================================


def test_init_lists_every_template() -> None:
    res = _run_clean(["init", "--list"])
    assert res.returncode == 0, res.stderr
    assert res.stderr == ""
    lines = res.stdout.splitlines()
    assert [line.split()[0] for line in lines] == list(TEMPLATES)
    for name, summary in TEMPLATE_SUMMARIES.items():
        assert f"{name:<16} {summary}" in res.stdout


def test_init_writes_a_valid_site_file_and_refuses_to_overwrite(tmp_path: Path) -> None:
    for name in TEMPLATES:
        out = tmp_path / f"{name}.toml"
        created = _run_clean(["init", "--template", name, "--out", out])
        assert created.returncode == 0, created.stderr
        assert created.stdout == ""
        assert f"wrote template {name} to {out}" in created.stderr
        expected_text = _template_path(name).read_text(encoding="utf-8")
        assert out.read_text(encoding="utf-8") == expected_text

        checked = _run_clean(["check", "--site", out])
        assert checked.returncode == 0, checked.stderr
        assert checked.stdout == ""

        out.write_text("kept", encoding="utf-8")
        refused = _run_clean(["init", "--template", name, "--out", out])
        assert refused.returncode == 2, refused.stderr
        assert refused.stdout == ""
        assert out.read_text(encoding="utf-8") == "kept"


def test_init_reports_an_output_filesystem_error_as_a_runtime_failure(
    tmp_path: Path,
) -> None:
    path = tmp_path / "absent" / "site.toml"
    res = _run_clean(["init", "--template", "small-cluster", "--out", path])
    assert res.returncode == 1, res.stderr
    assert res.stdout == ""
    assert "cannot create" in res.stderr
    assert str(path) in res.stderr
    assert not path.exists()


def test_init_stderr_write_failure_is_reported_without_a_panic(tmp_path: Path) -> None:
    path = tmp_path / "site.toml"
    with open("/dev/full", "wb") as stderr_full:
        res = run_bin_bytes(
            "eb-pipeline",
            ["init", "--template", "small-cluster", "--out", path],
            stdout=subprocess.PIPE,
            stderr=stderr_full,
        )
    assert res.returncode == 1


def test_init_hints_print_next_steps_on_stderr(tmp_path: Path) -> None:
    eessi_path = tmp_path / "site.toml"
    res = _run_clean(
        ["init", "--template", "eessi-site", "--hints", "--out", eessi_path]
    )
    assert res.returncode == 0, res.stderr
    assert "hint: check the site file" in res.stderr
    assert "hint: list target names" in res.stderr
    assert f"`eb-pipeline targets --site {eessi_path}`" in res.stderr
    assert "release 0.3.0" not in res.stderr

    ws_path = tmp_path / "workstation.toml"
    ws = _run_clean(["init", "--template", "workstation", "--hints", "--out", ws_path])
    assert ws.returncode == 0, ws.stderr
    assert "hint: check the site file" in ws.stderr
    assert "hint: list target names" not in ws.stderr

    on_stdout = _run_clean(["init", "--template", "small-cluster", "--hints"])
    assert on_stdout.returncode == 0, on_stdout.stderr
    assert "hint: write the template with --out site.toml" in on_stdout.stderr


def test_init_hints_from_environment_and_flag_override(tmp_path: Path) -> None:
    p1 = tmp_path / "from-env.toml"
    from_env = _run_clean(
        ["init", "--template", "small-cluster", "--out", p1],
        env={"EB_PIPELINE_INIT_HINTS": "1"},
    )
    assert from_env.returncode == 0, from_env.stderr
    assert "hint: list target names" in from_env.stderr

    p2 = tmp_path / "disabled-by-flag.toml"
    disabled = _run_clean(
        ["init", "--template", "small-cluster", "--hints=false", "--out", p2],
        env={"EB_PIPELINE_INIT_HINTS": "yes"},
    )
    assert disabled.returncode == 0, disabled.stderr
    assert "hint:" not in disabled.stderr

    bad_env = _run_clean(["init", "--list"], env={"EB_PIPELINE_INIT_HINTS": "maybe"})
    assert bad_env.returncode == 2, bad_env.stderr
    assert bad_env.stdout == ""
    assert "invalid value for EB_PIPELINE_INIT_HINTS: `maybe`" in bad_env.stderr

    bad_flag = _run_clean(["init", "--hints=bogus", "--list"])
    assert bad_flag.returncode == 2, bad_flag.stderr
    assert bad_flag.stdout == ""
    assert "invalid value for --hints: `bogus`" in bad_flag.stderr


def test_init_prints_on_stdout_and_refuses_an_unknown_name() -> None:
    expected = _template_path("small-cluster").read_text(encoding="utf-8")

    printed = _run_clean(["init", "--template", "small-cluster"])
    assert printed.returncode == 0, printed.stderr
    assert printed.stderr == ""
    assert printed.stdout == expected

    dash = _run_clean(["init", "--template", "small-cluster", "--out", "-"])
    assert dash.returncode == 0, dash.stderr
    assert dash.stderr == ""
    assert dash.stdout == expected

    unknown = _run_clean(["init", "--template", "nope"])
    assert unknown.returncode == 2, unknown.stderr
    assert unknown.stdout == ""
    assert "unknown template `nope`" in unknown.stderr

    missing = _run_clean(["init"])
    assert missing.returncode == 2, missing.stderr
    assert missing.stdout == ""
    assert "--template <TEMPLATE>" in missing.stderr


def test_init_succeeds_when_stdout_pipe_closes() -> None:
    assert _run_closed_stdout(["init", "--list"]).returncode == 0
    assert _run_closed_stdout(["init", "--template", "small-cluster"]).returncode == 0


def test_help_lists_dry_run_output_among_what_stdout_carries() -> None:
    res = _run_clean(["--help"])
    assert res.returncode == 0, res.stderr
    normalized = " ".join(res.stdout.split())
    assert "Output streams: stdout carries " in normalized
    carried = normalized.split("Output streams: stdout carries ", 1)[1].split(
        " output only.", 1
    )[0]
    for name in (
        "plan",
        "explain",
        "schema",
        "init",
        "targets",
        "run --dry-run",
        "watch --dry-run",
    ):
        assert name in carried, f"{name} missing from {carried!r}"


def test_help_and_version_report_stdout_write_failures() -> None:
    for option in ("--help", "--version"):
        with open("/dev/full", "wb") as stdout_full:
            res = run_bin_bytes(
                "eb-pipeline",
                [option],
                stdout=stdout_full,
                stderr=subprocess.PIPE,
            )
        assert res.returncode == 1, f"{option}: {res.stderr!r}"
        err = res.stderr.decode("utf-8", errors="replace")
        assert len(err.splitlines()) == 1, f"{option}: {err}"
        assert "ERROR [main] -: cannot write stdout:" in err, f"{option}: {err}"


def test_help_and_version_stdout_failures_do_not_panic_when_stderr_is_unwritable() -> None:
    for option in ("--help", "--version"):
        with open("/dev/full", "wb") as stdout_full, open(
            "/dev/full", "wb"
        ) as stderr_full:
            res = run_bin_bytes(
                "eb-pipeline",
                [option],
                stdout=stdout_full,
                stderr=stderr_full,
            )
        assert res.returncode == 1, option

        err_fd = closed_stdout_fd()
        try:
            with open("/dev/full", "wb") as stdout_full:
                res_pipe = run_bin_bytes(
                    "eb-pipeline",
                    [option],
                    stdout=stdout_full,
                    stderr=err_fd,
                )
        finally:
            os.close(err_fd)
        assert res_pipe.returncode == 1, option

        assert _run_closed_stdout([option]).returncode == 0, option


def test_help_names_the_eb_stack_stack_subcommands() -> None:
    res = _run_clean(["--help"])
    assert res.returncode == 0, res.stderr
    assert "eb-stack stack admit" in res.stdout
    assert "eb-stack stack shard" in res.stdout
    assert "eb-stack admit    " not in res.stdout
    assert "eb-stack shard    " not in res.stdout


def test_flags_fall_back_to_the_environment() -> None:
    small = _template_path("small-cluster")

    from_env = _run_clean(["check"], env={"EB_PIPELINE_SITE": str(small)})
    assert from_env.returncode == 0, from_env.stderr

    # A flag on the command line wins over the variable.
    from_cli = _run_clean(
        ["check", "--site", small],
        env={"EB_PIPELINE_SITE": "/nonexistent/site.toml"},
    )
    assert from_cli.returncode == 0, from_cli.stderr

    missing = _run_clean(["check"])
    assert missing.returncode == 2, missing.stderr


def test_site_values_come_from_the_environment() -> None:
    small = _template_path("small-cluster")

    overridden = _run_clean(
        ["explain", "--format", "json", "--site", small],
        env={"EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/from-env"},
    )
    assert overridden.returncode == 0, overridden.stderr
    assert "/opt/eb/from-env" in overridden.stdout
    explained = json.loads(overridden.stdout)
    assert explained["targets"][0]["site_prefix"] == "/opt/eb/from-env"
    assert (
        "filesystems.install_root set from EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT"
        in overridden.stderr
    )

    unknown = _run_clean(
        ["check", "--site", small],
        env={"EB_PIPELINE__FILESYSTEMS__NO_SUCH_KEY": "x"},
    )
    assert unknown.returncode == 2, unknown.stderr
    assert unknown.stdout == ""
    assert "no_such_key" in unknown.stderr


def test_env_override_policy_and_typed_values(tmp_path: Path) -> None:
    base_text = _template_path("small-cluster").read_text(encoding="utf-8")
    site = tmp_path / "site.toml"

    site.write_text(
        base_text.replace(
            'name = "small-lab"', 'name = "small-lab"\nenv_overrides = "none"', 1
        ),
        encoding="utf-8",
    )
    blocked = _run_clean(
        ["check", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/blocked"},
    )
    assert blocked.returncode == 2, blocked.stderr
    assert 'site.env_overrides = "none"' in blocked.stderr

    site.write_text(
        base_text.replace(
            'name = "small-lab"',
            (
                'name = "small-lab"\n'
                'env_overrides = ["filesystems.install_root", "filesystems.source_paths"]'
            ),
            1,
        ),
        encoding="utf-8",
    )
    disallowed = _run_clean(
        ["check", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__SCRATCH": "/scratch/disallowed"},
    )
    assert disallowed.returncode == 2, disallowed.stderr
    assert "does not list `filesystems.scratch`" in disallowed.stderr

    allowed = _run_clean(
        ["explain", "--format", "json", "--site", site],
        env={
            "EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/allowed",
            "EB_PIPELINE__FILESYSTEMS__SOURCE_PATHS": '["/opt/eb/s1","/opt/eb/s2"]',
        },
    )
    assert allowed.returncode == 0, allowed.stderr
    body = json.loads(allowed.stdout)
    assert body["targets"][0]["site_prefix"] == "/opt/eb/allowed"
    assert body["targets"][0]["env"]["EASYBUILD_SOURCEPATH"] == "/opt/eb/s1:/opt/eb/s2"

    self_override = _run_clean(
        ["check", "--site", site],
        env={"EB_PIPELINE__SITE__ENV_OVERRIDES": "all"},
    )
    assert self_override.returncode == 2, self_override.stderr
    assert "site.env_overrides is set in the site file only" in self_override.stderr

    # Validation still enforces cross-field invariants after typed overrides.
    bad_rotate = _run_clean(
        ["check", "--site", _template_path("small-cluster")],
        env={
            "EB_PIPELINE__LOGS__ROTATE__COMPRESS_AFTER_DAYS": "30",
            "EB_PIPELINE__LOGS__ROTATE__DELETE_AFTER_DAYS": "7",
        },
    )
    assert bad_rotate.returncode == 2, bad_rotate.stderr
    assert "logs.rotate.delete_after_days" in bad_rotate.stderr


@pytest.mark.parametrize(
    ("var_name", "value", "expected_fragment"),
    [
        (
            "EB_PIPELINE__FILESYSTEMS__",
            "x",
            "an override names SECTION__KEY in letters, digits and single underscores",
        ),
        (
            "EB_PIPELINE__FILESYSTEMS",
            "x",
            "`filesystems` is a table; name one of its keys",
        ),
        (
            "EB_PIPELINE__TARGETS",
            "x",
            "`targets` is an array of tables; set it in the site file",
        ),
        (
            "EB_PIPELINE__SCHEMA_VERSION__SUB",
            "1",
            "`schema_version` is not a table; an override cannot reach inside it",
        ),
    ],
)
def test_env_override_structural_and_syntax_errors(
    var_name: str, value: str, expected_fragment: str
) -> None:
    res = _run_clean(
        ["check", "--site", _template_path("small-cluster")],
        env={var_name: value},
    )
    assert res.returncode == 2, res.stderr
    assert res.stdout == ""
    assert expected_fragment in res.stderr


def test_help_and_the_exit_status_reference_list_the_codes_run_returns() -> None:
    res = _run_clean(["--help"])
    assert res.returncode == 0, res.stderr

    help_lines = res.stdout.splitlines()
    start = help_lines.index("Exit codes:") + 1
    help_codes: list[int] = []
    for line in help_lines[start:]:
        if not line:
            break
        first = line.split()[0]
        if first.isdigit():
            help_codes.append(int(first))

    page = (REPO_ROOT / "docs/orgmode/reference/exit-status.org").read_text(
        encoding="utf-8"
    )
    page_lines = page.splitlines()
    statuses_idx = page_lines.index("** Statuses")
    table_start = next(
        i for i in range(statuses_idx + 1, len(page_lines)) if page_lines[i].startswith("|")
    )
    page_codes: list[int] = []
    for line in page_lines[table_start:]:
        if not line.startswith("|"):
            break
        cell = line.strip("|").split("|", 1)[0].strip()
        if cell.isdigit():
            page_codes.append(int(cell))

    assert help_codes == [0, 1, 2, 75, 78, 130, 143], res.stdout
    assert page_codes == help_codes


# =============================================================================
# Section 2: targets and CI/CLI reference invariants (targets.rs)
# =============================================================================


def test_targets_prints_one_name_per_line_in_file_order() -> None:
    for name in TEMPLATES:
        path = _template_path(name)
        res = _run_clean(["targets", "--site", path])
        assert res.returncode == 0, f"{name}: {res.stderr}"
        want = "".join(f"{target}\n" for target in _target_names(path))
        assert res.stdout == want, name
        assert res.stderr == "", res.stderr


def test_targets_json_is_one_array_on_one_line() -> None:
    path = _template_path("eessi-site")
    res = _run_clean(["targets", "--format", "json", "--site", path])
    assert res.returncode == 0, res.stderr
    assert res.stderr == ""
    # A CI output takes `name=value` on one line, and a matrix reads the array.
    assert len(res.stdout.splitlines()) == 1, repr(res.stdout)
    names = json.loads(res.stdout)
    assert names == _target_names(path)
    assert len(names) > 1, names


def test_targets_invalid_site_file_exits_2_and_prints_no_names(tmp_path: Path) -> None:
    site = tmp_path / "site.toml"
    valid = _template_path("small-cluster").read_text(encoding="utf-8")
    site.write_text(f'{valid}\n[[targets]]\nname = "cpu"\n', encoding="utf-8")
    for fmt in ("text", "json"):
        res = _run_clean(["targets", "--format", fmt, "--site", site])
        assert res.returncode == 2, res.stderr
        assert res.stdout == ""
        assert "targets: duplicate name `cpu`" in res.stderr


def test_targets_reads_the_site_file_from_the_environment() -> None:
    path = _template_path("eessi-site")
    want = "".join(f"{target}\n" for target in _target_names(path))

    from_env = _run_clean(["targets"], env={"EB_PIPELINE_SITE": str(path)})
    assert from_env.returncode == 0, from_env.stderr
    assert from_env.stdout == want

    from_cli = _run_clean(
        ["targets", "--site", path],
        env={"EB_PIPELINE_SITE": "/nonexistent/site.toml"},
    )
    assert from_cli.returncode == 0, from_cli.stderr
    assert from_cli.stdout == want

    missing = _run_clean(["targets"])
    assert missing.returncode == 2, missing.stderr
    assert missing.stdout == ""
    assert "--site <SITE>" in missing.stderr

    bad_fmt = _run_clean(["targets", "--format", "yaml", "--site", path])
    assert bad_fmt.returncode == 2, bad_fmt.stderr
    assert bad_fmt.stdout == ""
    assert "invalid value `yaml` for --format" in bad_fmt.stderr


def test_targets_succeeds_when_stdout_pipe_closes() -> None:
    path = _template_path("eessi-site")
    assert _run_closed_stdout(["targets", "--site", path]).returncode == 0
    assert (
        _run_closed_stdout(["targets", "--format", "json", "--site", path]).returncode
        == 0
    )


def test_the_cli_reference_lists_targets_among_the_commands_and_streams() -> None:
    path = REPO_ROOT / "docs/orgmode/reference/cli.org"
    page = path.read_text(encoding="utf-8")
    lines = page.splitlines()
    assert any(
        line.startswith("| =targets= |") for line in lines
    ), f"{path} has no `targets` row in its table of commands"

    marker = lines.index("=eb-pipeline --help= prints:")
    begin = lines.index("#+begin_example", marker) + 1
    end = lines.index("#+end_example", begin)
    help_block = "".join(f"{line}\n" for line in lines[begin:end])

    res = _run_clean(["--help"])
    assert res.returncode == 0, res.stderr
    assert help_block == res.stdout, f"{path}: the `eb-pipeline --help` block"

    streams = next(
        (
            line
            for line in help_block.splitlines()
            if line.startswith("Output streams: stdout carries ")
        ),
        "",
    )
    assert " targets " in streams, repr(streams)


def test_watch_help_describes_exit_one_completely() -> None:
    res = _run_clean(["watch", "--help"])
    assert res.returncode == 0, res.stderr
    assert "plan or rebuild list could not be read or written" in res.stdout
    assert "state file did\n" not in res.stdout


def test_the_ci_example_runs_one_job_per_target() -> None:
    path = REPO_ROOT / "examples/ci/github-actions.yml"
    wf = path.read_text(encoding="utf-8")
    for needed in (
        "names=$(eb-pipeline targets --format json)",
        "target: ${{ fromJSON(needs.targets.outputs.names) }}",
        "fail-fast: false",
        "EB_PIPELINE_TARGET: ${{ matrix.target }}",
        "EB_PIPELINE_RUN_ID: ${{ github.run_id }}-${{ github.run_attempt }}-${{ matrix.target }}",
        "eb-pipeline run --result",
    ):
        assert needed in wf, f"{path} lacks `{needed}`"
    denied = [item for item in _deny_from_env() if item in wf]
    assert denied == [], f"{path}: {denied!r}"


def test_the_ci_example_builds_one_target_at_a_time() -> None:
    path = REPO_ROOT / "examples/ci/github-actions.yml"
    wf = path.read_text(encoding="utf-8")
    assert any(
        line.strip() == "max-parallel: 1" for line in wf.splitlines()
    ), f"{path} lacks `max-parallel: 1`"
    comment = " ".join(
        line.strip()[2:]
        for line in wf.splitlines()
        if line.strip().startswith("# ")
    )
    for needed in (
        "Raise max-parallel only when build_path has {target}",
        "its own first source path and, with staged rebuilds, its own state root",
    ):
        assert needed in comment, f"{path} lacks `{needed}`"


def test_the_ci_example_builds_a_target_for_one_dispatch_at_a_time() -> None:
    path = REPO_ROOT / "examples/ci/github-actions.yml"
    wf = path.read_text(encoding="utf-8")
    lines = wf.splitlines()
    assert not any(
        line.startswith("concurrency:") for line in lines
    ), f"{path}: a workflow-wide group runs one dispatch at a time"

    build_start = lines.index("  build:") + 1
    build_block: list[str] = []
    for line in lines[build_start:]:
        if line == "" or line.startswith("    "):
            build_block.append(line)
        else:
            break
    conc_start = build_block.index("    concurrency:") + 1
    group: list[str] = []
    for line in build_block[conc_start:]:
        if line.startswith("      "):
            group.append(line.strip())
        else:
            break
    assert group == [
        "group: eb-pipeline-${{ matrix.target }}",
        "cancel-in-progress: false",
    ], f"{path}: the build job's concurrency"

    guide = REPO_ROOT / "docs/orgmode/howto/build-from-ci.org"
    text = " ".join(guide.read_text(encoding="utf-8").split())
    for needed in (
        "The build job's =concurrency= group, =eb-pipeline-<target>=,",
        "=cancel-in-progress: false= leaves the running build alone",
        "GitHub keeps only one pending job per group, so a third dispatch replaces the waiting one",
        "It keeps two dispatches off one target, not off one path",
    ):
        assert needed in text, f"{guide} lacks `{needed}`"


# =============================================================================
# Section 3: check --stack-checks (stack_checks.rs)
# =============================================================================


def test_requested_checks_use_site_paths_and_selected_target_without_allocating(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--target",
            "cpu",
            "--stack-checks",
            "files,arch,cuda-cc,generation,known-failures",
        ],
    )
    assert out.returncode == 0, out.stderr
    expected = (
        "\n".join(
            [
                (
                    f"stack files --easystack {listing} "
                    "--easyconfigs /robot/easyconfigs "
                    "--easyconfigs-repo /repos/easyconfigs "
                    f"--sourcepath {site.root}/sources/cpu"
                ),
                (
                    f"stack arch --arch x86_64/amd/zen4 --easystack {listing} "
                    "--easyconfigs /robot/easyconfigs"
                ),
                (
                    f"stack cuda-cc --easystack {listing} "
                    "--easyconfigs /robot/easyconfigs"
                ),
                f"stack generation --easystack {listing}",
                (
                    "stack known-failures --arch x86_64/amd/zen4 "
                    f"--easystack {listing} --easyconfigs /robot/easyconfigs --strict"
                ),
            ]
        )
        + "\n"
    )
    assert site.calls("ebstack") == expected
    assert not (site.root / "srun.jobs").exists()


def test_stack_checks_without_target_uses_all_targets_and_deduplicates(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    text = site.site.read_text(encoding="utf-8").replace(
        'name = "gpu"',
        (
            'name = "gpu"\ncpu_target = "x86_64/amd/zen4"\n'
            '[[targets]]\nname = "arm"\ncpu_target = "aarch64/neoverse_v2"'
        ),
        1,
    )
    site.site.write_text(text, encoding="utf-8")
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "files,arch",
        ],
    )
    assert out.returncode == 0, out.stderr
    expected = (
        "\n".join(
            [
                (
                    f"stack files --easystack {listing} "
                    "--easyconfigs /robot/easyconfigs "
                    "--easyconfigs-repo /repos/easyconfigs "
                    f"--sourcepath {site.root}/sources/cpu "
                    f"--sourcepath {site.root}/sources/gpu "
                    f"--sourcepath {site.root}/sources/arm"
                ),
                (
                    "stack arch --arch x86_64/amd/zen4 --arch aarch64/neoverse_v2 "
                    f"--easystack {listing} --easyconfigs /robot/easyconfigs"
                ),
            ]
        )
        + "\n"
    )
    assert site.calls("ebstack") == expected


def test_no_stack_checks_preserves_plain_check_and_a_failure_fails_check(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    plain = _run_site(site, ["check", "--site", site.site])
    assert plain.returncode == 0, plain.stderr
    assert site.calls("ebstack") == ""

    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")
    failed = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "files,generation",
        ],
        env={"STUB_EB_STACK_FAIL": "1"},
    )
    assert failed.returncode == 1, failed.stderr
    assert "files failed with status 1" in failed.stderr
    assert "generation failed with status 1" in failed.stderr
    assert "eb-stack checks failed: files, generation" in failed.stderr


def test_the_target_variable_alone_does_not_ask_for_stack_checks(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    inherited = _run_site(
        site,
        ["check", "--site", site.site],
        env={"EB_PIPELINE_TARGET": "cpu"},
    )
    assert inherited.returncode == 0, inherited.stderr
    assert site.calls("ebstack") == ""

    typed = _run_site(site, ["check", "--site", site.site, "--target", "cpu"])
    assert typed.returncode == 2, typed.stderr
    assert "requires '--stack-checks" in typed.stderr


def test_a_stack_check_usage_exit_is_preserved(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    output = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "files",
        ],
        env={"STUB_EB_STACK_FAIL": "2"},
    )
    assert output.returncode == 2, output.stderr
    assert "files failed with status 2" in output.stderr


def test_stack_checks_combine_multiple_failure_exit_codes_by_priority(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    write_exec(
        site.stubs / "eb-stack",
        """#!/bin/sh
echo "$*" >> "$STUB_DIR/ebstack.calls"
case "$2" in
  files) exit 2 ;;
  generation) exit 1 ;;
  cuda-cc) kill -TERM $$ ;;
  arch) kill -INT $$ ;;
esac
exit 0
""",
    )
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    usage_over_fail = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "files,generation",
        ],
    )
    assert usage_over_fail.returncode == 2, usage_over_fail.stderr
    assert "files failed with status 2" in usage_over_fail.stderr
    assert "generation failed with status 1" in usage_over_fail.stderr
    assert "eb-stack checks failed: files, generation" in usage_over_fail.stderr

    sig_over_fail = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "generation,cuda-cc",
        ],
    )
    assert sig_over_fail.returncode == 143, sig_over_fail.stderr
    assert "generation failed with status 1" in sig_over_fail.stderr
    assert "cuda-cc failed with status 143" in sig_over_fail.stderr

    int_over_term = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "cuda-cc,arch",
        ],
    )
    assert int_over_term.returncode == 130, int_over_term.stderr
    assert "cuda-cc failed with status 143" in int_over_term.stderr
    assert "arch failed with status 130" in int_over_term.stderr


def test_stack_checks_require_a_list_and_validate_the_target_before_starting(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    missing = _run_site(
        site,
        ["check", "--site", site.site, "--stack-checks", "files"],
    )
    assert missing.returncode == 2, missing.stderr
    assert "--stack-checks requires --list" in missing.stderr

    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")
    unknown = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--target",
            "missing",
            "--stack-checks",
            "arch",
        ],
    )
    assert unknown.returncode == 2, unknown.stderr
    assert site.calls("ebstack") == ""

    bad_name = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "unknown-check",
        ],
    )
    assert bad_name.returncode == 2, bad_name.stderr
    assert "invalid value `unknown-check` for --stack-checks" in bad_name.stderr
    assert site.calls("ebstack") == ""

    from_env = _run_site(
        site,
        ["check", "--site", site.site, "--stack-checks", "generation"],
        env={"EB_PIPELINE_LIST": str(listing)},
    )
    assert from_env.returncode == 0, from_env.stderr
    assert site.calls("ebstack") == f"stack generation --easystack {listing}\n"


@pytest.mark.parametrize(
    ("name", "body", "checks", "phrase"),
    [
        (
            "build.list",
            "Pkg-1.0.eb\n",
            "generation",
            "needs an easystack .yml or .yaml path",
        ),
        (
            "stack.yml",
            "easyconfigs: []\n",
            "provided,files",
            "cannot combine provided with easystack checks",
        ),
        (
            "stack.yml",
            "easyconfigs: []\n",
            "generation,buildenv,provided",
            "cannot combine buildenv and provided with easystack checks",
        ),
    ],
)
def test_easystack_checks_refuse_a_plain_build_list(
    site_factory: Callable[[str], SiteFixture],
    name: str,
    body: str,
    checks: str,
    phrase: str,
) -> None:
    site = _stack_checks_site(site_factory)
    listing = site.root / name
    listing.write_text(body, encoding="utf-8")

    output = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            checks,
        ],
    )
    assert output.returncode == 2, f"{phrase}: {output.stderr}"
    assert site.calls("ebstack") == "", phrase
    assert phrase in output.stderr, f"{phrase}: {output.stderr}"


def test_plain_list_checks_run_together_on_one_build_list(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    listing = site.root / "build.list"
    listing.write_text("Pkg-1.0-foss-2026.1.eb\n", encoding="utf-8")

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "provided,buildenv",
        ],
    )
    assert out.returncode == 0, out.stderr
    expected = (
        "\n".join(
            [
                f"stack provided --build-list {listing} --baseline-lock /locks/baseline.json --strict",
                f"stack buildenv --build-list {listing} --strict",
            ]
        )
        + "\n"
    )
    assert site.calls("ebstack") == expected


def test_stack_checks_missing_eb_stack_reports_failure(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _stack_checks_site(site_factory)
    text = site.site.read_text(encoding="utf-8")
    text += f'\n[site.tools.eb_stack]\nbin = "{site.root}/missing-eb-stack"\n'
    site.site.write_text(text, encoding="utf-8")
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--list",
            listing,
            "--stack-checks",
            "files,generation",
        ],
    )
    assert out.returncode == 1, out.stderr
    assert "cannot start" in out.stderr
    assert "eb-stack checks failed: files, generation" in out.stderr


def test_check_from_commit_refuses_invalid_json_from_a_successful_eb_stack(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    write_exec(
        site.stubs / "eb-stack",
        '#!/bin/sh\necho "$*" >> "$STUB_DIR/ebstack.calls"\nprintf \'{\'\n',
    )
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    output = _run_site(site, ["check", "--list", listing, "--check-from-commit"])
    assert output.returncode == 1, output.stderr
    assert "eb-stack stack from-commit wrote invalid JSON" in output.stderr
    assert site.calls("ebstack") == f"stack from-commit --easystack {listing} --json\n"


def test_shadow_refuses_invalid_json_from_a_successful_eb_stack(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory(
        """
[shards]
enabled = false
easyconfigs = ["/recipes/local"]
installed_modules_dirs = ["/base/cpu"]
"""
    )
    write_exec(
        site.stubs / "eb-stack",
        """#!/bin/sh
echo "$*" >> "$STUB_DIR/gap.calls"
case "$1 $2" in
  "stack gap")
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--out-dir" ]; then out=$2; shift; fi
      shift
    done
    mkdir -p "$out"
    exit 0;;
  "stack shadow")
    printf '{'
    exit 0;;
esac
exit 2
""",
    )
    out_dir = site.root / "gap-report"
    output = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
    )
    assert output.returncode == 1, output.stderr
    assert "eb-stack stack shadow wrote invalid JSON" in output.stderr
    assert not (out_dir / "shadow.json").exists()
    assert (
        "stack shadow --easyconfigs /recipes/local --base /base/cpu --json\n"
        in site.calls("gap")
    )


# =============================================================================
# Section 4: check --check-from-commit (from_commit_check.rs)
# =============================================================================


def test_ordinary_check_matches_main_and_starts_no_from_commit_process(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    out = _run_site(site, ["check", "--site", site.site])
    assert out.returncode == 0, out.stderr
    assert out.stdout == ""
    assert out.stderr == "INFO [check] t: site file is valid\n"
    assert site.calls("ebstack") == ""


def test_from_commit_invokes_eb_stack_with_json_and_repo_flags(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    listing = site.root / "20261011-eb-5.4.0-demo.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")
    repos = site.root / "easyconfigs"
    repos.mkdir(parents=True)

    out = _run_site(
        site,
        [
            "check",
            "--list",
            listing,
            "--check-from-commit",
            "--easyconfigs-repo",
            repos,
            "--easybuild-version",
            "5.4.0",
        ],
    )
    assert out.returncode == 0, out.stderr
    assert out.stdout.strip() == "{}"
    first_call = (
        f"stack from-commit --easystack {listing} --json "
        f"--easyconfigs-repo {repos} --easybuild-version 5.4.0\n"
    )
    assert site.calls("ebstack") == first_call

    blocks = site.root / "easyblocks"
    blocks.mkdir(parents=True)
    with_blocks = _run_site(
        site,
        [
            "check",
            "--check-from-commit",
            "--easyconfigs-repo",
            repos,
            "--easyblocks-repo",
            blocks,
            "--easybuild-version",
            "5.4.0",
        ],
        env={"EB_PIPELINE_LIST": str(listing)},
    )
    assert with_blocks.returncode == 0, with_blocks.stderr
    second_call = (
        f"stack from-commit --easystack {listing} --json "
        f"--easyconfigs-repo {repos} --easyblocks-repo {blocks} "
        "--easybuild-version 5.4.0\n"
    )
    assert site.calls("ebstack") == first_call + second_call


def test_from_commit_flag_dependencies(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    no_list = _run_site(site, ["check", "--check-from-commit"])
    assert no_list.returncode == 2, no_list.stderr
    assert "--check-from-commit requires --list" in no_list.stderr

    for extra_args in (
        ["--easyconfigs-repo", str(site.root)],
        ["--easyblocks-repo", str(site.root)],
        ["--easybuild-version", "5.4.0"],
    ):
        res = _run_site(site, ["check", "--site", site.site, *extra_args])
        assert res.returncode == 2, f"{extra_args}: {res.stderr}"
        assert "require --check-from-commit" in res.stderr


@pytest.mark.parametrize("version", ["   ", "5.4.0\n5.5.0"])
def test_empty_or_control_easybuild_versions_fail_before_list_loading(
    site_factory: Callable[[str], SiteFixture],
    version: str,
) -> None:
    site = site_factory("")
    output = _run_site(
        site,
        [
            "check",
            "--list",
            "not-read.yml",
            "--check-from-commit",
            "--easybuild-version",
            version,
        ],
    )
    assert output.returncode == 2, output.stderr
    assert (
        "--easybuild-version must be non-empty and contain no control characters"
        in output.stderr
    )
    assert site.calls("ebstack") == ""


def test_from_commit_without_site_uses_the_stub_on_path(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(site, ["check", "--list", listing, "--check-from-commit"])
    assert out.returncode == 0, out.stderr
    assert site.calls("ebstack") == f"stack from-commit --easystack {listing} --json\n"


def test_from_commit_propagates_eb_stack_failure(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    listing = site.root / "stack.yaml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(
        site,
        ["check", "--list", listing, "--check-from-commit"],
        env={"STUB_EB_STACK_FAIL": "1"},
    )
    assert out.returncode == 1, out.stderr
    assert "from-commit failed with status 1" in out.stderr


def test_from_commit_preserves_an_eb_stack_signal_exit_code(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    write_exec(site.stubs / "eb-stack", "#!/bin/sh\nkill -TERM $$\n")
    listing = site.root / "stack.yaml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    out = _run_site(site, ["check", "--list", listing, "--check-from-commit"])
    assert out.returncode == 143, out.stderr
    assert "from-commit failed with status 143" in out.stderr


def test_from_commit_missing_eb_stack_is_a_usage_error(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory(
        """
[site.tools.eb_stack]
bin = "@ROOT@/missing-eb-stack"
"""
    )
    listing = site.root / "stack.yaml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    output = _run_site(
        site,
        ["check", "--site", site.site, "--list", listing, "--check-from-commit"],
    )
    assert output.returncode == 2, output.stderr
    assert "cannot run" in output.stderr


def test_check_from_commit_refuses_a_plain_build_list(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    listing = site.root / "site.list"
    listing.write_text("Pkg-1.0.eb\n", encoding="utf-8")

    out = _run_site(site, ["check", "--list", listing, "--check-from-commit"])
    assert out.returncode == 2, out.stderr
    assert site.calls("ebstack") == ""
    assert "easystack .yml or .yaml" in out.stderr


def test_plain_check_still_requires_a_site(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    out = _run_site(site, ["check"])
    assert out.returncode == 2, out.stderr
    assert "--site" in out.stderr


def test_from_commit_reports_a_stdout_write_failure(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = site_factory("")
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")

    closed = _run_closed_stdout(
        ["check", "--list", listing, "--check-from-commit"],
        env=_site_env(site),
    )
    assert closed.returncode == 0, closed.stderr

    write_exec(
        site.stubs / "eb-stack",
        "#!/bin/sh\ndd if=/dev/zero bs=65536 count=2 2>/dev/null | tr '\\0' x\n",
    )
    with open("/dev/full", "wb") as stdout_full:
        output = run_bin_bytes(
            "eb-pipeline",
            ["check", "--list", listing, "--check-from-commit"],
            env=_site_env(site),
            stdout=stdout_full,
            stderr=subprocess.PIPE,
        )
    assert output.returncode == 1, output.stderr
    assert b"cannot write stdout:" in output.stderr


# =============================================================================
# Section 5: check --gap-out and --shadow (gap.rs)
# =============================================================================


def test_gap_and_shadow_use_the_site_paths_and_keep_eb_stack_outputs(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel"},
    )
    assert out.returncode == 0, out.stderr
    assert site.calls("gap") == (
        "stack gap --site /local/cpu/modules/all --site /local/gpu/modules/all "
        "--installed /base/cpu --installed /base/accel --installed /base/gpu "
        "--easyconfigs /recipes/local --easyconfigs /recipes/extra "
        f"--generation 2026.1 --out-dir {out_dir}\n"
        "stack shadow --easyconfigs /recipes/local --easyconfigs /recipes/extra "
        "--base /base/cpu --base /base/accel --base /base/gpu --json\n"
    )
    summary_line = (
        "site=1 in-stack=0 filtered=0 open-layer=0 recipe=1 "
        f"open-easyconfigs=0 no-recipe=0 excluded=0 out={out_dir}\n"
    )
    assert out.stdout == summary_line
    assert (out_dir / "gap.stdout.log").read_text(encoding="utf-8") == summary_line
    assert (out_dir / "shadow.json").read_text(encoding="utf-8") == (
        '{"hits":[],"recipes":1,"base_names":2,"same":0,"different":0,"unversioned":0}\n'
    )
    assert (out_dir / "gap.tsv").is_file()
    assert (out_dir / "roots.txt").is_file()
    assert (out_dir / "gap.stderr.log").read_text(encoding="utf-8") == "gap warning\n"
    assert (
        (out_dir / "shadow.stderr.log").read_text(encoding="utf-8")
        == "shadow warning\n"
    )


def test_gap_without_shadow_skips_shadow_and_splits_env_paths(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-only"

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
        ],
        env={"GAP_BASE": "/base/accel:/base/cpu:/base/extra"},
    )
    assert out.returncode == 0, out.stderr
    assert site.calls("gap") == (
        "stack gap --site /local/cpu/modules/all --site /local/gpu/modules/all "
        "--installed /base/cpu --installed /base/accel --installed /base/extra "
        "--installed /base/gpu --easyconfigs /recipes/local --easyconfigs /recipes/extra "
        f"--generation 2026.1 --out-dir {out_dir}\n"
    )
    assert not (out_dir / "shadow.json").exists()
    assert not (out_dir / "shadow.stderr.log").exists()


def test_plain_check_is_byte_identical_and_starts_nothing(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    plain = _run_site(site, ["check", "--site", site.site])
    assert plain.returncode == 0, plain.stderr
    assert plain.stdout == ""
    assert plain.stderr == "INFO [check] t: site file is valid\n"
    assert site.calls("gap") == ""


def test_gap_options_require_each_other(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    no_generation = _run_site(
        site, ["check", "--site", site.site, "--gap-out", out_dir]
    )
    assert no_generation.returncode == 2, no_generation.stderr
    assert "--gap-out requires --generation" in no_generation.stderr

    no_out = _run_site(
        site, ["check", "--site", site.site, "--generation", "2026.1"]
    )
    assert no_out.returncode == 2, no_out.stderr
    assert "--generation requires --gap-out" in no_out.stderr

    shadow_only = _run_site(site, ["check", "--site", site.site, "--shadow"])
    assert shadow_only.returncode == 2, shadow_only.stderr
    assert "--shadow requires --gap-out" in shadow_only.stderr


@pytest.mark.parametrize("generation", ["   ", "2026.1\n2026.2"])
def test_empty_or_control_generations_fail_before_site_loading(
    tmp_path: Path,
    generation: str,
) -> None:
    output = _run_clean(
        [
            "check",
            "--site",
            "not-read.toml",
            "--gap-out",
            "not-written",
            "--generation",
            generation,
        ],
        cwd=tmp_path,
    )
    assert output.returncode == 2, output.stderr
    assert (
        "--generation must be non-empty and contain no control characters"
        in output.stderr
    )
    assert not (tmp_path / "not-written").exists()


def test_gap_missing_env_or_configured_trees_are_usage_errors(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    configured = _gap_site(site_factory)
    unset_env = _run_site(
        configured,
        [
            "check",
            "--site",
            configured.site,
            "--gap-out",
            configured.root / "gap-unset",
            "--generation",
            "2026.1",
        ],
        env={"GAP_BASE": None},
    )
    assert unset_env.returncode == 2, unset_env.stderr
    assert "shards.installed_modules_dirs_from_env: GAP_BASE is unset" in unset_env.stderr
    assert configured.calls("gap") == ""

    bare = site_factory("")
    no_base = _run_site(
        bare,
        [
            "check",
            "--site",
            bare.site,
            "--gap-out",
            bare.root / "gap-nobase",
            "--generation",
            "2026.1",
        ],
    )
    assert no_base.returncode == 2, no_base.stderr
    assert "--gap-out needs" in no_base.stderr
    assert bare.calls("ebstack") == ""

    no_recipes_site = site_factory(
        """
[shards]
enabled = false
installed_modules_dirs = ["/base/cpu"]
"""
    )
    no_recipes = _run_site(
        no_recipes_site,
        [
            "check",
            "--site",
            no_recipes_site.site,
            "--gap-out",
            no_recipes_site.root / "gap-norecipes",
            "--generation",
            "2026.1",
        ],
    )
    assert no_recipes.returncode == 2, no_recipes.stderr
    assert "--gap-out needs a recipe tree" in no_recipes.stderr
    assert no_recipes_site.calls("ebstack") == ""


def test_gap_missing_eb_stack_is_a_usage_error(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    text = site.site.read_text(encoding="utf-8")
    text += f'\n[site.tools.eb_stack]\nbin = "{site.root}/missing-eb-stack"\n'
    site.site.write_text(text, encoding="utf-8")
    out_dir = site.root / "gap-report"

    output = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
        ],
        env={"GAP_BASE": "/base/accel"},
    )
    assert output.returncode == 2, output.stderr
    assert "cannot run" in output.stderr


def test_shadow_failure_is_returned_after_its_json_is_written(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_SHADOW_EXIT": "1"},
    )
    assert out.returncode == 1, out.stderr
    assert (out_dir / "shadow.json").is_file()
    assert "stack shadow" in out.stderr
    assert "exited 1" in out.stderr


def test_gap_subprocess_signal_keeps_the_shell_exit_code(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_SHADOW_SIGNAL": "TERM"},
    )
    assert out.returncode == 143, out.stderr
    assert (out_dir / "shadow.json").is_file()


def test_a_gap_failure_stops_before_shadow(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    out = _run_site(
        site,
        [
            "check",
            "--site",
            site.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_GAP_EXIT": "2"},
    )
    assert out.returncode == 2, out.stderr
    assert len(site.calls("gap").splitlines()) == 1
    assert not (out_dir / "shadow.json").exists()
    assert (out_dir / "gap.stderr.log").is_file()


def test_gap_reports_a_stdout_write_failure(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    site = _gap_site(site_factory)
    out_dir = site.root / "gap-report"

    with open("/dev/full", "wb") as stdout_full:
        out = run_bin_bytes(
            "eb-pipeline",
            [
                "check",
                "--site",
                site.site,
                "--gap-out",
                out_dir,
                "--generation",
                "2026.1",
            ],
            env=_site_env(
                site,
                {"GAP_BASE": "/base/accel", "STUB_GAP_LARGE_OUTPUT": "1"},
            ),
            stdout=stdout_full,
            stderr=subprocess.PIPE,
        )
    assert out.returncode == 1, out.stderr
    assert b"cannot write stdout:" in out.stderr

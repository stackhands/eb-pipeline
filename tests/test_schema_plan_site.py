"""Black-box contracts for schema, init, targets, explain, check, and plan.

Mirrors the CLI behavior locked by the Rust suites: exit codes, stdout and
stderr text, JSON plan shape, native wrapper argv, easystack lists, package
plans, offline-bundle flags, and the template placeholder lint.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tomllib
from pathlib import Path

import pytest

from helpers import (
    REPO_ROOT,
    SiteFixture,
    bin_path,
    clean_env,
    closed_stdout_fd,
    run_bin,
    run_bin_bytes,
    write_exec,
)

TEMPLATES = ("workstation", "small-cluster", "eessi-site")
TEMPLATE_DIR = REPO_ROOT / "templates"
EB_STACK_FIXTURES = REPO_ROOT / "tests" / "fixtures" / "eb-stack"
NATIVE_LIST_PLAN_SHA256 = "9ea95fec712eeeac9ac07758976f918e8a61cc945c0ba5f878fe2d458661fc64"

TEMPLATE_SUMMARIES = {
    "workstation": (
        "One machine, no scheduler: every phase runs on this host; "
        "no EESSI, quota or licences"
    ),
    "small-cluster": "Slurm, one CPU target; no EESSI, inode quota or licences",
    "eessi-site": (
        "Slurm, CPU and GPU targets on an EESSI site layer, with quota, caches and licences"
    ),
}

CORE_PHASES = [
    "preflight",
    "licences",
    "shard",
    "sources",
    "admission",
    "build",
    "checks",
    "caches",
    "logs",
]

SCHEMA_SECTIONS = (
    "top level",
    "site",
    "site.tools",
    "site.tools.<tool>",
    "scheduler",
    "phase_defaults",
    "targets[]",
    "targets[].phases",
    "targets[].route",
    "targets[].select",
    "targets[].hardware",
    "targets[].cpu_hardware",
    "targets[].build_types.<name>",
    "filesystems",
    "list",
    "admission",
    "shards",
    "resume",
    "attest",
    "sources",
    "sources.assets[]",
    "sources.foreign[]",
    "modules",
    "modules.eessi",
    "modules.env[]",
    "caches",
    "caches.targets[]",
    "checks",
    "logs",
    "logs.rotate",
    "rebuild",
    "licences",
    "easyblocks_pins",
    "licences.required",
    "environment",
    "notify",
    "sbom",
    "watch",
    "watch.abi_drift",
    "closure",
    "install",
    "install.tools[]",
    "build_types.<name>",
    "built_sources[]",
    "inventory",
)

REQUIRED_SCHEMA_KEYS = {
    "schema_version",
    "kind",
    "name",
    "env_overrides",
    "eb_stack",
    "eb_keep_logs",
    "eb_staged_rebuild",
    "eb_where",
    "bin",
    "min_version",
    "launch",
    "common_args",
    "job_name_template",
    "build",
    "short",
    "cpu",
    "cache",
    "plan",
    "eb_optarch",
    "build_lists",
    "cpu_target",
    "ledger_config",
    "staged",
    "software_root",
    "modules_root",
    "max_parallel",
    "option",
    "value",
    "when_absent",
    "strip",
    "aliases",
    "exclude_option",
    "separator",
    "vendor_id",
    "cpu_family",
    "model",
    "scratch",
    "tmp",
    "install_root",
    "log_root",
    "job_dir",
    "source_paths",
    "build_path",
    "configs_repo",
    "export_install_vars",
    "quota_cmd",
    "reservations",
    "live_jobs_cmd",
    "default_footprint",
    "required",
    "easyconfigs",
    "installed_modules_dirs",
    "prefetch",
    "offline_wrapper",
    "sha256",
    "consumer",
    "url",
    "path",
    "format",
    "toolchain",
    "init",
    "shell",
    "shell_init",
    "lmod_cmd",
    "quota_gpfs",
    "quota_json",
    "quota_user",
    "live_jobs_user",
    "live_jobs_skip",
    "mmlsquota",
    "sbatch",
    "squeue",
    "scancel",
    "anchor",
    "finalize",
    "gids",
    "easyconfigs_url",
    "planning_robot_paths",
    "planning_module_dirs",
    "planning_modulepath_match",
    "unuse_path",
    "keep_failed",
    "compress_after_days",
    "delete_after_days",
    "backend",
    "lock_timeout",
    "enforce",
    "apply",
    "webhook",
    "out_dir",
    "enabled",
}

MINIMAL = """\
schema_version = 1
kind = "site"
[site]
name = "t"
[scheduler]
kind = "slurm"
launch = "/opt/slurm/bin/srun"
[phase_defaults]
build = "-p batch -c 4"
short = "-p batch -c 1"
[[targets]]
name = "cpu"
eb_optarch = "GCC:-march=a"
[targets.phases]
build = "-p big -c 64"
[targets.build_types.test]
eb_optarch = "GCC:-march=b"
[[targets]]
name = "other"
[filesystems]
scratch = "/scratch/x"
tmp = "/scratch/x/tmp"
build_path = "/scratch/x/build"
install_root = "/opt/eb"
log_root = "/opt/eb/logs"
[modules]
init = []
"""

SELECT_LIST = (
    "A-1.0.eb\n"
    "B-1.0.eb --only-targets=other\n"
    "C-1.0.eb --only-targets=x,other --rebuild\n"
    "D-1.0.eb --only-targets x\n"
    "E-1.0.eb --only-targets=x\n"
)

EB_STACK_GAP = r"""#!/bin/sh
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

_LINT_ROOTS = ("/opt", "/srv", "/scratch")
_LINT_EXTS = {
    "eb",
    "json",
    "toml",
    "list",
    "lock",
    "sh",
    "log",
    "txt",
    "py",
    "yaml",
    "yml",
    "cfg",
    "conf",
    "md",
    "gz",
    "tar",
}


def template_path(name: str) -> Path:
    return TEMPLATE_DIR / f"{name}.toml"


def cli(args, *, env=None, cwd=None, timeout=30.0):
    return run_bin(
        "eb-pipeline",
        args,
        env=env,
        cwd=cwd,
        strip_eessi=True,
        strip_pipeline_vars=True,
        timeout=timeout,
    )


def site_env(fix: SiteFixture, extra=None) -> dict:
    env = {
        "PATH": f"{fix.stubs}{os.pathsep}{os.environ.get('PATH', '')}",
        "STUB_DIR": str(fix.root),
    }
    if extra:
        env.update(extra)
    return env


def site_cli(fix: SiteFixture, args, *, env=None, cwd=None, timeout=30.0):
    return cli(args, env=site_env(fix, env), cwd=cwd, timeout=timeout)


def assert_usage(result, *fragments: str) -> None:
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    for fragment in fragments:
        assert fragment in result.stderr, result.stderr


def materialize(directory: Path, site_text: str, list_text: str):
    directory.mkdir(parents=True, exist_ok=True)
    site = directory / "site.toml"
    listing = directory / "l.txt"
    site.write_text(site_text)
    listing.write_text(list_text)
    return site, listing


def plan_run(site, listing, target, *extra, env=None, build_type="production"):
    return cli(
        [
            "plan",
            "--site",
            site,
            "--list",
            listing,
            "--target",
            target,
            "--build-type",
            build_type,
            *extra,
        ],
        env=env,
    )


def plan_ok(site, listing, target, *extra, env=None, build_type="production"):
    result = plan_run(site, listing, target, *extra, env=env, build_type=build_type)
    assert result.returncode == 0, result.stderr
    assert result.stdout.endswith("\n")
    return json.loads(result.stdout)


def phase(plan: dict, name: str) -> dict:
    found = [item for item in plan["phases"] if item["name"] == name]
    assert len(found) == 1, (name, [item["name"] for item in plan["phases"]])
    return found[0]


def argv_of(command: dict) -> list[str]:
    return list(command["argv"])


def phase_names(plan: dict) -> list[str]:
    return [item["name"] for item in plan["phases"]]


def build_names(plan: dict) -> list[str]:
    return [
        command["name"]
        for command in phase(plan, "build")["commands"]
        if command["name"].startswith("build:")
    ]


def command_named(plan: dict, phase_name: str, command_name: str) -> dict:
    found = [
        command
        for command in phase(plan, phase_name)["commands"]
        if command["name"] == command_name
    ]
    assert len(found) == 1, command_name
    return found[0]


def build_tails(plan: dict) -> list[tuple[str, list[str]]]:
    tails = []
    for command in phase(plan, "build")["commands"]:
        if not command["name"].startswith("build:"):
            continue
        argv = argv_of(command)
        at = next(index for index, word in enumerate(argv) if word.endswith(".eb"))
        later = next((index for index, word in enumerate(argv[at:]) if word == "eb"), None)
        end = len(argv) if later is None else at + later
        tails.append((command["name"], argv[at:end]))
    return tails


def target_names(path: Path) -> list[str]:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    return [item["name"] for item in data["targets"]]


def with_target(extra: str) -> str:
    return MINIMAL.replace('name = "other"', f'name = "other"\n{extra}', 1)


def easystack_site(root: Path, extra: str = "") -> Path:
    root.mkdir(parents=True, exist_ok=True)
    if extra and not extra.endswith("\n"):
        extra += "\n"
    site = root / "site.toml"
    rendered = root.as_posix()
    site.write_text(
        f"""\
schema_version = 1
kind = "site"
[site]
name = "t"
[site.tools.eb_staged_rebuild]
bin = "eb-staged-rebuild"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
{extra}[filesystems]
scratch = "{rendered}/scratch"
tmp = "{rendered}/tmp"
build_path = "{rendered}/build"
install_root = "{rendered}/install"
log_root = "{rendered}/logs"
[modules]
init = []
[rebuild]
staged = true
"""
    )
    return site


def stack_site(factory) -> SiteFixture:
    fix = factory(
        """
[shards]
enabled = false
easyconfigs = ["/robot/easyconfigs"]
[sbom]
enabled = false
lock = "/locks/baseline.json"
"""
    )
    text = fix.site.read_text(encoding="utf-8")
    text = text.replace(
        'name = "cpu"',
        'name = "cpu"\ncpu_target = "x86_64/amd/zen4"',
        1,
    )
    text = text.replace(
        "[filesystems]",
        '[filesystems]\nsource_paths = ["%s/sources/{target}"]\nconfigs_repo = "/repos/easyconfigs"'
        % fix.root.as_posix(),
        1,
    )
    text = text.replace('kind = "local"', 'kind = "slurm"\nlaunch = "/bin/false"', 1)
    fix.site.write_text(text)
    return fix


def gap_site(factory) -> SiteFixture:
    fix = factory(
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
    write_exec(fix.stubs / "eb-stack", EB_STACK_GAP)
    text = fix.site.read_text(encoding="utf-8")
    text = text.replace(
        'name = "cpu"',
        'name = "cpu"\nmodules_root = "/local/cpu/modules"',
        1,
    )
    text = text.replace(
        'name = "gpu"',
        'name = "gpu"\nmodules_root = "/local/gpu/modules"',
        1,
    )
    fix.site.write_text(text)
    return fix


def _lint_path_ok(path: str) -> bool:
    return any(path == root or path.startswith(root + "/") for root in _LINT_ROOTS)


def _lint_host_ok(host: str) -> bool:
    return host in {"example.org", "invalid"} or host.endswith(
        (".example.org", ".invalid")
    )


def _lint_looks_like_host(token: str) -> bool:
    if "/" in token or "." not in token:
        return False
    if token.startswith(("-", ".")):
        return False
    for char in token:
        if not (char.islower() or char.isdigit() or char in ".-"):
            return False
    label = token.rsplit(".", 1)[1]
    if len(label) < 2 or not label.isalpha() or not label.islower():
        return False
    return label not in _LINT_EXTS


def _lint_check_token(key: str, raw: str, hits: list[str]) -> None:
    trimmed = raw.strip("'\"()[]")
    if not trimmed or (trimmed.startswith("<") and trimmed.endswith(">")):
        return
    token = trimmed.rsplit("@", 1)[-1]
    if token.startswith("/"):
        if not _lint_path_ok(token):
            hits.append(
                f"{key}: path `{token}` is not under /opt, /srv or /scratch "
                "and not a placeholder"
            )
    elif _lint_looks_like_host(token) and not _lint_host_ok(token):
        hits.append(f"{key}: host `{token}` is not under example.org or .invalid")


def _lint_words(value: str):
    word: list[str] = []
    for char in value:
        if char in " \t\r\n":
            if word:
                yield "".join(word)
                word = []
        else:
            word.append(char)
    if word:
        yield "".join(word)


def _lint_parts(word: str):
    part: list[str] = []
    for char in word:
        if char in ":,=;":
            yield "".join(part)
            part = []
        else:
            part.append(char)
    yield "".join(part)


def _lint_check_value(key: str, value: str, deny: list[str], hits: list[str]) -> None:
    for item in deny:
        if item in value:
            hits.append(f"{key}: value contains the denied text `{item}`")
    for word in _lint_words(value):
        if "://" in word:
            rest = word[word.index("://") + 3 :]
            cut = next((index for index, char in enumerate(rest) if char in "/?#"), len(rest))
            authority = rest[:cut]
            host_port = authority.rsplit("@", 1)[-1]
            host = host_port.split(":", 1)[0]
            if not _lint_host_ok(host):
                hits.append(
                    f"{key}: host `{host}` is not under example.org or .invalid"
                )
            continue
        for raw in _lint_parts(word):
            _lint_check_token(key, raw, hits)


def _lint_walk(key: str, value, deny: list[str], hits: list[str]) -> None:
    if isinstance(value, str):
        _lint_check_value(key, value, deny, hits)
    elif isinstance(value, list):
        for item in value:
            _lint_walk(key, item, deny, hits)
    elif isinstance(value, dict):
        for child in sorted(value):
            dotted = child if not key else f"{key}.{child}"
            _lint_walk(dotted, value[child], deny, hits)


def lint_hits(text: str, deny: list[str] | None = None) -> list[str]:
    """Placeholder lint with the same path, host, and deny rules as the binary."""
    try:
        root = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        return [f"not valid TOML: {exc}"]
    hits: list[str] = []
    _lint_walk("", root, list(deny or []), hits)
    return hits


def deny_from_env() -> list[str]:
    raw = os.environ.get("EB_PIPELINE_LINT_DENY")
    if not raw:
        return []
    denied = []
    for part in raw.split(","):
        trimmed = part.strip(" \t\r\n")
        if trimmed:
            denied.append(trimmed)
    return denied


def _closed(args) -> subprocess.CompletedProcess[bytes]:
    fd = closed_stdout_fd()
    try:
        return run_bin_bytes("eb-pipeline", args, stdout=fd, stderr=subprocess.PIPE)
    finally:
        os.close(fd)


# --- schema ---


def test_schema_lists_every_section_and_required_key():
    result = cli(["schema"])
    assert result.returncode == 0
    assert result.stderr == ""
    text = result.stdout
    assert text.startswith('Site file reference (kind = "site", schema_version = 1)\n')
    assert "Unknown keys are errors. Absent optional sections are skipped.\n" in text
    positions = []
    for section in SCHEMA_SECTIONS:
        position = text.find(f"\n[{section}]\n")
        assert position >= 0, section
        positions.append(position)
    assert positions == sorted(positions)
    fields = re.findall(r"(?m)^  ([A-Za-z0-9_]+) \((.+)\)$", text)
    assert len(fields) >= len(REQUIRED_SCHEMA_KEYS)
    keys = {key for key, _meta in fields}
    assert REQUIRED_SCHEMA_KEYS <= keys
    for _key, meta in fields:
        assert "required" in meta or "optional" in meta
        assert meta.split(",", 1)[0].strip()
    assert "<log_root>/<log-stamp>/<target>/" in text


def test_schema_rejects_an_unexpected_argument_and_prints_help():
    refused = cli(["schema", "--format", "json"])
    assert_usage(refused, "unexpected argument `--format`")
    help_result = cli(["schema", "--help"])
    assert help_result.returncode == 0
    assert help_result.stderr == ""
    assert "Usage: eb-pipeline schema" in help_result.stdout


def test_schema_succeeds_when_stdout_consumer_closes():
    result = _closed(["schema"])
    assert result.returncode == 0, result.stderr


# --- init ---


def test_init_lists_every_template():
    result = cli(["init", "--list"])
    assert result.returncode == 0, result.stderr
    assert result.stderr == ""
    lines = result.stdout.splitlines()
    assert [line.split()[0] for line in lines] == list(TEMPLATES)
    for name, summary in TEMPLATE_SUMMARIES.items():
        assert f"{name:<16} {summary}" in result.stdout


@pytest.mark.parametrize("name", TEMPLATES)
def test_init_writes_template_checks_it_and_refuses_overwrite(tmp_path, name):
    path = tmp_path / f"{name}.toml"
    written = cli(["init", "--template", name, "--out", path])
    assert written.returncode == 0, written.stderr
    assert written.stdout == ""
    assert path.read_text(encoding="utf-8") == template_path(name).read_text(encoding="utf-8")
    assert f"wrote template {name} to {path}" in written.stderr
    checked = cli(["check", "--site", path])
    assert checked.returncode == 0, checked.stderr
    assert checked.stdout == ""
    assert "site file is valid" in checked.stderr
    path.write_text("kept")
    again = cli(["init", "--template", name, "--out", path])
    assert again.returncode == 2, again.stderr
    assert again.stdout == ""
    assert "cannot create" in again.stderr
    assert "File exists" in again.stderr
    assert path.read_text(encoding="utf-8") == "kept"


def test_init_prints_on_stdout_and_refuses_an_unknown_name():
    printed = cli(["init", "--template", "small-cluster"])
    assert printed.returncode == 0, printed.stderr
    assert printed.stderr == ""
    assert printed.stdout == template_path("small-cluster").read_text(encoding="utf-8")
    dash = cli(["init", "--template", "small-cluster", "--out", "-"])
    assert dash.returncode == 0, dash.stderr
    assert dash.stdout == printed.stdout
    unknown = cli(["init", "--template", "nope"])
    assert_usage(
        unknown,
        "unknown template `nope`; known: workstation, small-cluster, eessi-site",
    )
    missing = cli(["init"])
    assert_usage(missing, "--template <TEMPLATE>")


def test_init_reports_a_missing_parent_directory(tmp_path):
    path = tmp_path / "absent" / "site.toml"
    result = cli(["init", "--template", "small-cluster", "--out", path])
    assert result.returncode == 1, result.stderr
    assert result.stdout == ""
    assert "cannot create" in result.stderr
    assert str(path) in result.stderr
    assert not path.exists()


def test_init_stderr_write_failure_is_a_runtime_error(tmp_path):
    path = tmp_path / "site.toml"
    with open("/dev/full", "wb") as full:
        result = subprocess.run(
            [bin_path("eb-pipeline"), "init", "--template", "small-cluster", "--out", str(path)],
            stdout=subprocess.PIPE,
            stderr=full,
            stdin=subprocess.DEVNULL,
            env=clean_env(strip_pipeline_vars=True),
            check=False,
        )
    assert result.returncode == 1


def test_init_hints_name_check_and_targets(tmp_path):
    path = tmp_path / "site.toml"
    result = cli(["init", "--template", "eessi-site", "--hints", "--out", path])
    assert result.returncode == 0, result.stderr
    assert "hint: check the site file" in result.stderr
    assert "hint: list target names" in result.stderr
    assert f"`eb-pipeline targets --site {path}`" in result.stderr
    assert "release 0.3.0" not in result.stderr
    workstation = tmp_path / "workstation.toml"
    hinted = cli(["init", "--template", "workstation", "--hints", "--out", workstation])
    assert hinted.returncode == 0, hinted.stderr
    assert "hint: check the site file" in hinted.stderr
    assert "hint: list target names" not in hinted.stderr
    stdout_hints = cli(["init", "--template", "small-cluster", "--hints"])
    assert stdout_hints.returncode == 0, stdout_hints.stderr
    assert "hint: write the template with --out site.toml" in stdout_hints.stderr


def test_init_hints_come_from_the_environment_and_reject_junk(tmp_path):
    path = tmp_path / "site.toml"
    enabled = cli(
        ["init", "--template", "small-cluster", "--out", path],
        env={"EB_PIPELINE_INIT_HINTS": "yes"},
    )
    assert enabled.returncode == 0, enabled.stderr
    assert "hint: list target names" in enabled.stderr
    refused = cli(["init", "--list"], env={"EB_PIPELINE_INIT_HINTS": "maybe"})
    assert_usage(refused, "invalid value for EB_PIPELINE_INIT_HINTS: `maybe`")


def test_init_list_and_template_succeed_when_stdout_closes():
    assert _closed(["init", "--list"]).returncode == 0
    assert _closed(["init", "--template", "small-cluster"]).returncode == 0


# --- targets ---


@pytest.mark.parametrize("name", TEMPLATES)
def test_targets_text_is_file_order(name):
    path = template_path(name)
    result = cli(["targets", "--site", path])
    assert result.returncode == 0, result.stderr
    assert result.stderr == ""
    assert result.stdout == "".join(f"{item}\n" for item in target_names(path))


def test_targets_json_is_one_array_on_one_line():
    path = template_path("eessi-site")
    result = cli(["targets", "--format", "json", "--site", path])
    assert result.returncode == 0, result.stderr
    assert result.stderr == ""
    assert result.stdout.count("\n") == 1
    names = json.loads(result.stdout)
    assert names == target_names(path)
    assert len(names) > 1


def test_targets_invalid_site_exits_2_and_prints_no_names(tmp_path):
    site = tmp_path / "site.toml"
    site.write_text(template_path("small-cluster").read_text(encoding="utf-8") + '\n[[targets]]\nname = "cpu"\n')
    for fmt in ("text", "json"):
        result = cli(["targets", "--format", fmt, "--site", site])
        assert result.returncode == 2, result.stderr
        assert result.stdout == ""
        assert "targets: duplicate name `cpu`" in result.stderr


def test_targets_read_the_site_from_the_environment():
    path = template_path("eessi-site")
    from_env = cli(["targets"], env={"EB_PIPELINE_SITE": str(path)})
    assert from_env.returncode == 0, from_env.stderr
    assert from_env.stdout == "".join(f"{item}\n" for item in target_names(path))
    flagged = cli(
        ["targets", "--site", path],
        env={"EB_PIPELINE_SITE": "/nonexistent/site.toml"},
    )
    assert flagged.returncode == 0, flagged.stderr
    assert flagged.stdout == from_env.stdout
    missing = cli(["targets"])
    assert_usage(missing, "--site <SITE>")


def test_targets_formats_succeed_when_stdout_closes():
    path = template_path("eessi-site")
    assert _closed(["targets", "--site", str(path)]).returncode == 0
    assert _closed(["targets", "--format", "json", "--site", str(path)]).returncode == 0


def test_ci_example_runs_one_job_per_target_without_denied_names():
    path = REPO_ROOT / "examples" / "ci" / "github-actions.yml"
    workflow = path.read_text(encoding="utf-8")
    for needed in (
        "names=$(eb-pipeline targets --format json)",
        "target: ${{ fromJSON(needs.targets.outputs.names) }}",
        "fail-fast: false",
        "EB_PIPELINE_TARGET: ${{ matrix.target }}",
        "EB_PIPELINE_RUN_ID: ${{ github.run_id }}-${{ github.run_attempt }}-${{ matrix.target }}",
        "eb-pipeline run --result",
        "max-parallel: 1",
    ):
        assert needed in workflow, needed
    denied = [item for item in deny_from_env() if item in workflow]
    assert denied == []
    comments = " ".join(
        line.strip()[2:] for line in workflow.splitlines() if line.strip().startswith("# ")
    )
    assert "Raise max-parallel only when build_path has {target}" in comments
    assert "its own first source path and, with staged rebuilds, its own state root" in comments
    assert not any(line.startswith("concurrency:") for line in workflow.splitlines())


# --- explain ---


@pytest.mark.parametrize("fmt", ["toml", "json"])
def test_explain_prints_toml_and_json(fmt):
    result = cli(
        [
            "explain",
            "--site",
            template_path("eessi-site"),
            "--target",
            "gpu-a",
            "--format",
            fmt,
        ]
    )
    assert result.returncode == 0, result.stderr
    assert "EESSI_ACCELERATOR_TARGET_OVERRIDE" in result.stdout
    closed = _closed(
        [
            "explain",
            "--site",
            str(template_path("eessi-site")),
            "--format",
            fmt,
        ]
    )
    assert closed.returncode == 0, closed.stderr


def test_explain_applies_target_and_build_type_overrides(tmp_path):
    site, _listing = materialize(tmp_path, MINIMAL, "")
    tested = cli(
        [
            "explain",
            "--format",
            "json",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "test",
        ]
    )
    assert tested.returncode == 0, tested.stderr
    cpu = json.loads(tested.stdout)["targets"][0]
    assert cpu["name"] == "cpu"
    assert cpu["eb_optarch"] == "GCC:-march=b"
    assert cpu["phases"]["build"]["args"] == "-p big -c 64"
    assert cpu["phases"]["short"]["args"] == "-p batch -c 1"
    produced = cli(
        [
            "explain",
            "--format",
            "json",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "production",
        ]
    )
    assert json.loads(produced.stdout)["targets"][0]["eb_optarch"] == "GCC:-march=a"
    other = cli(
        [
            "explain",
            "--format",
            "json",
            "--site",
            site,
            "--target",
            "other",
            "--build-type",
            "production",
        ]
    )
    launch = json.loads(other.stdout)["targets"][0]["phases"]["build"]["launch"]
    assert launch == [
        "/opt/slurm/bin/srun",
        "--job-name=t-production-build",
        "-p",
        "batch",
        "-c",
        "4",
    ]
    missing = cli(["explain", "--format", "json", "--site", site, "--target", "nope"])
    assert_usage(missing, "unknown target `nope`")


def test_explain_build_type_from_the_environment_and_the_flag_wins(tmp_path):
    site, _listing = materialize(tmp_path, MINIMAL, "")
    from_env = cli(
        ["explain", "--format", "json", "--site", site, "--target", "cpu"],
        env={"EB_PIPELINE_BUILD_TYPE": "test", "EB_PIPELINE_TARGET": "other"},
    )
    assert from_env.returncode == 0, from_env.stderr
    body = json.loads(from_env.stdout)
    assert body["build_type"] == "test"
    assert [item["name"] for item in body["targets"]] == ["cpu"]
    assert body["targets"][0]["eb_optarch"] == "GCC:-march=b"
    flagged = cli(
        [
            "explain",
            "--format",
            "json",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "production",
        ],
        env={"EB_PIPELINE_BUILD_TYPE": "test"},
    )
    assert json.loads(flagged.stdout)["targets"][0]["eb_optarch"] == "GCC:-march=a"


def test_explain_names_the_site_file_and_the_site(tmp_path):
    site, _listing = materialize(tmp_path, MINIMAL, "")
    result = cli(["explain", "--format", "json", "--site", site, "--target", "cpu"])
    assert result.returncode == 0, result.stderr
    env = json.loads(result.stdout)["targets"][0]["env"]
    assert env["EB_PIPELINE_SITE_NAME"] == "t"
    assert env["EB_PIPELINE_SITE"].startswith("/")
    assert env["EB_PIPELINE_SITE"].endswith("/site.toml")
    toml_result = cli(["explain", "--format", "toml", "--site", site, "--target", "cpu"])
    assert toml_result.returncode == 0, toml_result.stderr
    assert "EB_PIPELINE_SITE_NAME" in toml_result.stdout
    assert "EB_PIPELINE_SITE" in toml_result.stdout


@pytest.mark.parametrize("build_type", ["   ", "production\nother"])
def test_explain_refuses_empty_or_control_build_type(build_type):
    result = cli(
        ["explain", "--site", template_path("eessi-site"), "--build-type", build_type]
    )
    assert_usage(result, "--build-type must be non-empty and contain no control characters")


def test_explain_env_override_sets_install_root_and_rejects_unknown_keys():
    site = template_path("small-cluster")
    overridden = cli(
        ["explain", "--format", "json", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/from-env"},
    )
    assert overridden.returncode == 0, overridden.stderr
    assert "/opt/eb/from-env" in overridden.stdout
    assert (
        "filesystems.install_root set from EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT"
        in overridden.stderr
    )
    unknown = cli(
        ["check", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__NO_SUCH_KEY": "x"},
    )
    assert unknown.returncode == 2, unknown.stderr
    assert unknown.stdout == ""
    assert "unknown field `no_such_key`" in unknown.stderr
    assert "EB_PIPELINE__FILESYSTEMS__NO_SUCH_KEY" in unknown.stderr


def test_explain_env_overrides_honor_none_and_an_allow_list(tmp_path):
    blocked = MINIMAL.replace('name = "t"', 'name = "t"\nenv_overrides = "none"', 1)
    site, _listing = materialize(tmp_path, blocked, "")
    refused = cli(
        ["explain", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/from-env"},
    )
    assert refused.returncode == 2, refused.stderr
    assert 'env_overrides = "none"' in refused.stderr
    allowed = MINIMAL.replace(
        'name = "t"',
        'name = "t"\nenv_overrides = ["filesystems.install_root"]',
        1,
    )
    site.write_text(allowed)
    scratch = cli(
        ["check", "--site", site],
        env={"EB_PIPELINE__FILESYSTEMS__SCRATCH": "/scratch/nope"},
    )
    assert scratch.returncode == 2, scratch.stderr
    assert "filesystems.scratch" in scratch.stderr
    install = cli(
        ["explain", "--format", "json", "--site", site, "--target", "cpu"],
        env={"EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT": "/opt/eb/allowed"},
    )
    assert install.returncode == 0, install.stderr
    assert "/opt/eb/allowed" in install.stdout


def test_explain_eessi_site_installs_publish_prefix_and_cpu_target():
    result = cli(
        [
            "explain",
            "--format",
            "json",
            "--site",
            REPO_ROOT / "docs/orgmode/howto/site-installs/site.toml",
        ]
    )
    assert result.returncode == 0, result.stderr
    targets = json.loads(result.stdout)["targets"]
    assert len(targets) == 2
    for target in targets:
        assert target["env"]["EESSI_SITE_SOFTWARE_PREFIX"] == target["site_prefix"]
        assert target["env"]["EESSI_SOFTWARE_SUBDIR_OVERRIDE"] == target["cpu_target"]


def test_eessi_template_has_one_default_target():
    result = cli(["explain", "--format", "json", "--site", template_path("eessi-site")])
    assert result.returncode == 0, result.stderr
    defaults = [item["name"] for item in json.loads(result.stdout)["targets"] if item["default"]]
    assert defaults == ["cpu-a"]


# --- check ---


def test_check_exit_codes_and_reserved_stdout():
    ok = cli(["check", "--site", template_path("small-cluster")])
    assert ok.returncode == 0, ok.stderr
    assert ok.stdout == ""
    assert "site file is valid" in ok.stderr
    assert_usage(cli(["check"]), "--site")


def test_check_rejects_a_wrong_kind(tmp_path):
    site, _listing = materialize(
        tmp_path, MINIMAL.replace('kind = "site"', 'kind = "target"', 1), ""
    )
    result = cli(["check", "--site", site])
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    assert 'kind: expected "site", found "target"' in result.stderr
    assert "1 problem(s) in the site file" in result.stderr


@pytest.mark.parametrize(
    ("needle", "replacement"),
    [
        ("schema_version = 1", 'schema_version = 1\nsurprise = 1'),
        ('[site]\nname = "t"', '[site]\nname = "t"\nsurprise = 1'),
        ("[modules]\ninit = []", "[modules]\ninit = []\nsurprise = 1"),
        ('name = "other"', 'name = "other"\nsurprise = 1'),
    ],
)
def test_check_rejects_unknown_keys(tmp_path, needle, replacement):
    site, _listing = materialize(tmp_path, MINIMAL.replace(needle, replacement, 1), "")
    result = cli(["check", "--site", site])
    assert_usage(result, "unknown field `surprise`")


def test_check_requires_scheduler_and_allows_a_site_without_modules(tmp_path):
    cut = '[scheduler]\nkind = "slurm"\nlaunch = "/opt/slurm/bin/srun"\n'
    assert cut in MINIMAL
    missing, _listing = materialize(tmp_path, MINIMAL.replace(cut, "", 1), "")
    refused = cli(["check", "--site", missing])
    assert refused.returncode == 2, refused.stderr
    assert "scheduler" in refused.stderr
    optional = MINIMAL.replace("[modules]\ninit = []\n", "", 1)
    assert optional != MINIMAL
    site = tmp_path / "optional.toml"
    site.write_text(optional)
    accepted = cli(["check", "--site", site])
    assert accepted.returncode == 0, accepted.stderr


def test_check_rejects_a_bad_scheduler_duplicate_targets_and_module_fields(tmp_path):
    torque, _listing = materialize(
        tmp_path, MINIMAL.replace('kind = "slurm"', 'kind = "torque"', 1), ""
    )
    bad_kind = cli(["check", "--site", torque])
    assert bad_kind.returncode == 2
    assert "scheduler.kind: expected slurm or local, found `torque`" in bad_kind.stderr
    duplicate = tmp_path / "duplicate.toml"
    duplicate.write_text(MINIMAL.replace('name = "other"', 'name = "cpu"', 1))
    dup = cli(["check", "--site", duplicate])
    assert dup.returncode == 2
    assert "targets: duplicate name `cpu`" in dup.stderr
    spaced = tmp_path / "spaced.toml"
    spaced.write_text(MINIMAL.replace("init = []", 'init = ["Foo Bar"]', 1))
    space = cli(["check", "--site", spaced])
    assert space.returncode == 2
    assert "modules.init: `Foo Bar` has white space" in space.stderr
    shell = tmp_path / "shell.toml"
    shell.write_text(MINIMAL.replace("init = []", 'init = []\nshell = "zsh"', 1))
    bad_shell = cli(["check", "--site", shell])
    assert bad_shell.returncode == 2
    assert "modules.shell: removed in 0.11.0" in bad_shell.stderr


def test_check_log_rotation_bounds_and_plan_rotate_argv(tmp_path):
    def rotate_site(body: str) -> str:
        return f"{MINIMAL}[logs]\n[logs.rotate]\n{body}"

    for bad in ("delete_after_days = 365\n", "compress_after_days = 30\ndelete_after_days = 30\n"):
        site = tmp_path / "rotate.toml"
        site.write_text(rotate_site(bad))
        result = cli(["check", "--site", site])
        assert result.returncode == 2, bad + result.stderr
        assert "compress_after_days" in result.stderr or "delete_after_days" in result.stderr
    early = tmp_path / "early.toml"
    early.write_text(rotate_site("compress_after_days = 30\ndelete_after_days = 7\n"))
    early_result = cli(["check", "--site", early])
    assert early_result.returncode == 2
    assert "logs.rotate.delete_after_days:" in early_result.stderr
    assert "must be greater than compress_after_days (30), found 7" in early_result.stderr
    ok_text = rotate_site("compress_after_days = 30\ndelete_after_days = 365\n")
    site, listing = materialize(tmp_path / "ok", ok_text, "Foo-1.0-foss-2025a.eb\n")
    assert cli(["check", "--site", site]).returncode == 0
    plan = plan_ok(site, listing, "other")
    argv = argv_of(phase(plan, "logs")["commands"][0])
    index = argv.index("eb-keep-logs")
    assert argv[index + 1 :] == [
        "rotate",
        "/opt/eb/logs",
        "--compress-after",
        "30",
        "--delete-after",
        "365",
        "--lock-timeout",
        "0",
    ]
    compress_only = tmp_path / "compress.toml"
    compress_only.write_text(rotate_site("compress_after_days = 30\n"))
    assert cli(["check", "--site", compress_only]).returncode == 0


def test_check_lists_dir_and_probe_tools(tmp_path, site_factory):
    listed = MINIMAL.replace(
        'name = "other"',
        'name = "other"\nbuild_lists = ["a.list"]',
        1,
    )
    site = tmp_path / "site.toml"
    site.write_text(listed)
    lists = tmp_path / "lists"
    lists.mkdir()
    missing = cli(["check", "--site", site, "--lists-dir", lists])
    assert missing.returncode == 2, missing.stderr
    assert "targets.other.build_lists: `a.list` not found" in missing.stderr
    (lists / "a.list").write_text("x\n")
    found = cli(["check", "--site", site, "--lists-dir", lists])
    assert found.returncode == 0, found.stderr
    fix = site_factory()
    probed = site_cli(fix, ["check", "--site", fix.site, "--probe-tools"])
    assert probed.returncode == 0, probed.stderr
    assert "site file is valid" in probed.stderr
    fix.site.write_text(fix.site.read_text(encoding="utf-8").replace('min_version = "0.2"', 'min_version = "9.0"', 1))
    low = site_cli(fix, ["check", "--site", fix.site, "--probe-tools"])
    assert low.returncode == 2, low.stderr
    assert "below min_version" in low.stderr
    assert "eb_keep_logs" in low.stderr


def test_check_warns_when_admission_has_no_live_jobs_user(tmp_path):
    text = template_path("eessi-site").read_text(encoding="utf-8")
    without = text.replace('live_jobs_user = "build-user"\n', "")
    assert without != text
    path = tmp_path / "site.toml"
    for body, warns in ((without, True), (text, False)):
        path.write_text(body)
        result = cli(["check", "--site", path])
        assert result.returncode == 0, result.stderr
        assert ("admission.live_jobs_user is unset" in result.stderr) is warns


def test_check_licence_gate_and_shared_ledger_fail_closed(tmp_path):
    licensed = MINIMAL + '[licences]\nenforce = true\n[licences.required]\nsoftware = ["Foo"]\n'
    site, _listing = materialize(tmp_path, licensed, "")
    result = cli(["check", "--site", site])
    assert result.returncode == 2, result.stderr
    assert "licences" in result.stderr
    shared = MINIMAL + '[rebuild]\nstaged = true\nledger_config = "/etc/eb/ledger.json"\n'
    site.write_text(shared)
    shared_result = cli(["check", "--site", site])
    assert shared_result.returncode == 2, shared_result.stderr
    assert "targets.other:" in shared_result.stderr
    assert "targets.cpu" in shared_result.stderr
    assert "/etc/eb/ledger.json" in shared_result.stderr
    own = shared.replace(
        'name = "other"',
        'name = "other"\nledger_config = "/etc/eb/ledger-other.json"',
        1,
    )
    site.write_text(own)
    assert cli(["check", "--site", site]).returncode == 0
    explained = cli(["explain", "--format", "json", "--site", site])
    targets = json.loads(explained.stdout)["targets"]
    assert targets[0]["ledger_config"] == "/etc/eb/ledger.json"
    assert targets[1]["ledger_config"] == "/etc/eb/ledger-other.json"
    unstaged = shared.replace('name = "other"', 'name = "other"\nstaged = false', 1)
    site.write_text(unstaged)
    assert cli(["check", "--site", site]).returncode == 0


def test_check_flags_fall_back_to_the_environment():
    path = template_path("small-cluster")
    from_env = cli(["check"], env={"EB_PIPELINE_SITE": str(path)})
    assert from_env.returncode == 0, from_env.stderr
    flagged = cli(
        ["check", "--site", path],
        env={"EB_PIPELINE_SITE": "/nonexistent/site.toml"},
    )
    assert flagged.returncode == 0, flagged.stderr
    assert_usage(cli(["check"]), "--site")


def test_stack_checks_use_site_paths_and_preserve_failures(site_factory):
    fix = stack_site(site_factory)
    plain = site_cli(fix, ["check", "--site", fix.site])
    assert plain.returncode == 0, plain.stderr
    assert fix.calls("ebstack") == ""
    listing = fix.root / "stack.yml"
    listing.write_text("easyconfigs: []\n")
    ran = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--list",
            listing,
            "--target",
            "cpu",
            "--stack-checks",
            "files,arch,cuda-cc,generation,known-failures",
        ],
    )
    assert ran.returncode == 0, ran.stderr
    root = fix.root.as_posix()
    expected = "\n".join(
        [
            f"stack files --easystack {listing} --easyconfigs /robot/easyconfigs --easyconfigs-repo /repos/easyconfigs --sourcepath {root}/sources/cpu",
            f"stack arch --arch x86_64/amd/zen4 --easystack {listing} --easyconfigs /robot/easyconfigs",
            f"stack cuda-cc --easystack {listing} --easyconfigs /robot/easyconfigs",
            f"stack generation --easystack {listing}",
            f"stack known-failures --arch x86_64/amd/zen4 --easystack {listing} --easyconfigs /robot/easyconfigs --strict",
        ]
    )
    assert fix.calls("ebstack") == expected + "\n"
    assert not (fix.root / "srun.jobs").exists()
    failed = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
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


def test_stack_checks_validate_before_starting_and_keep_usage_status(site_factory):
    fix = stack_site(site_factory)
    inherited = site_cli(
        fix,
        ["check", "--site", fix.site],
        env={"EB_PIPELINE_TARGET": "cpu"},
    )
    assert inherited.returncode == 0, inherited.stderr
    assert fix.calls("ebstack") == ""
    typed = site_cli(fix, ["check", "--site", fix.site, "--target", "cpu"])
    assert_usage(typed, "requires '--stack-checks")
    missing_list = site_cli(fix, ["check", "--site", fix.site, "--stack-checks", "files"])
    assert_usage(missing_list, "--stack-checks requires --list")
    listing = fix.root / "stack.yml"
    listing.write_text("easyconfigs: []\n")
    unknown = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--list",
            listing,
            "--target",
            "missing",
            "--stack-checks",
            "arch",
        ],
    )
    assert unknown.returncode == 2, unknown.stderr
    assert fix.calls("ebstack") == ""
    usage = site_cli(
        fix,
        ["check", "--site", fix.site, "--list", listing, "--stack-checks", "files"],
        env={"STUB_EB_STACK_FAIL": "2"},
    )
    assert usage.returncode == 2, usage.stderr
    assert "files failed with status 2" in usage.stderr
    bad_name = site_cli(
        fix,
        ["check", "--site", fix.site, "--list", listing, "--stack-checks", "nope"],
    )
    assert_usage(bad_name, "invalid value `nope` for --stack-checks")


@pytest.mark.parametrize(
    ("filename", "body", "checks", "phrase"),
    [
        ("build.list", "Pkg-1.0.eb\n", "generation", "needs an easystack .yml or .yaml path"),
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
def test_easystack_checks_refuse_a_mismatched_list(site_factory, filename, body, checks, phrase):
    fix = stack_site(site_factory)
    listing = fix.root / filename
    listing.write_text(body)
    result = site_cli(
        fix,
        ["check", "--site", fix.site, "--list", listing, "--stack-checks", checks],
    )
    assert result.returncode == 2, result.stderr
    assert phrase in result.stderr
    assert fix.calls("ebstack") == ""


def test_plain_list_checks_run_together(site_factory):
    fix = stack_site(site_factory)
    listing = fix.root / "build.list"
    listing.write_text("Pkg-1.0-foss-2026.1.eb\n")
    result = site_cli(
        fix,
        ["check", "--site", fix.site, "--list", listing, "--stack-checks", "provided,buildenv"],
    )
    assert result.returncode == 0, result.stderr
    expected = "\n".join(
        [
            f"stack provided --build-list {listing} --baseline-lock /locks/baseline.json --strict",
            f"stack buildenv --build-list {listing} --strict",
        ]
    )
    assert fix.calls("ebstack") == expected + "\n"


def test_from_commit_invokes_eb_stack_and_refuses_a_plain_list(site_factory):
    fix = site_factory()
    plain = site_cli(fix, ["check", "--site", fix.site])
    assert plain.returncode == 0, plain.stderr
    assert plain.stdout == ""
    assert plain.stderr == "INFO [check] t: site file is valid\n"
    assert fix.calls("ebstack") == ""
    listing = fix.root / "20261011-eb-5.4.0-demo.yml"
    listing.write_text("easyconfigs: []\n")
    repos = fix.root / "easyconfigs"
    repos.mkdir()
    ran = site_cli(
        fix,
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
    assert ran.returncode == 0, ran.stderr
    assert ran.stdout.strip() == "{}"
    assert fix.calls("ebstack") == (
        f"stack from-commit --easystack {listing} --json "
        f"--easyconfigs-repo {repos} --easybuild-version 5.4.0\n"
    )
    bare = fix.root / "stack.yml"
    bare.write_text("easyconfigs: []\n")
    without_site = site_cli(fix, ["check", "--list", bare, "--check-from-commit"])
    assert without_site.returncode == 0, without_site.stderr
    assert f"stack from-commit --easystack {bare} --json\n" in fix.calls("ebstack")
    plain_list = fix.root / "site.list"
    plain_list.write_text("Pkg-1.0.eb\n")
    refused = site_cli(fix, ["check", "--list", plain_list, "--check-from-commit"])
    assert refused.returncode == 2, refused.stderr
    assert "easystack .yml or .yaml" in refused.stderr
    assert str(plain_list) not in fix.calls("ebstack")


@pytest.mark.parametrize("version", ["   ", "5.4.0\n5.5.0"])
def test_from_commit_rejects_empty_or_control_versions(site_factory, version):
    fix = site_factory()
    result = site_cli(
        fix,
        [
            "check",
            "--list",
            "not-read.yml",
            "--check-from-commit",
            "--easybuild-version",
            version,
        ],
    )
    assert result.returncode == 2, result.stderr
    assert "--easybuild-version must be non-empty and contain no control characters" in result.stderr
    assert fix.calls("ebstack") == ""


def test_from_commit_propagates_status_signal_and_a_missing_binary(site_factory):
    fix = site_factory()
    listing = fix.root / "stack.yaml"
    listing.write_text("easyconfigs: []\n")
    failed = site_cli(
        fix,
        ["check", "--list", listing, "--check-from-commit"],
        env={"STUB_EB_STACK_FAIL": "1"},
    )
    assert failed.returncode == 1, failed.stderr
    assert "from-commit failed with status 1" in failed.stderr
    write_exec(fix.stubs / "eb-stack", "#!/bin/sh\nkill -TERM $$\n")
    signalled = site_cli(fix, ["check", "--list", listing, "--check-from-commit"])
    assert signalled.returncode == 143, signalled.stderr
    assert "from-commit failed with status 143" in signalled.stderr
    write_exec(
        fix.stubs / "eb-stack",
        '#!/bin/sh\necho "$*" >> "$STUB_DIR/ebstack.calls"\nprintf \'{\'\n',
    )
    invalid = site_cli(fix, ["check", "--list", listing, "--check-from-commit"])
    assert invalid.returncode == 1, invalid.stderr
    assert "eb-stack stack from-commit wrote invalid JSON" in invalid.stderr
    missing = site_factory('[site.tools.eb_stack]\nbin = "@ROOT@/missing-eb-stack"\n')
    easy = missing.root / "stack.yaml"
    easy.write_text("easyconfigs: []\n")
    absent = site_cli(
        missing,
        ["check", "--site", missing.site, "--list", easy, "--check-from-commit"],
    )
    assert absent.returncode == 2, absent.stderr
    assert "cannot run" in absent.stderr


def test_from_commit_reports_a_stdout_write_failure(site_factory):
    fix = site_factory()
    write_exec(
        fix.stubs / "eb-stack",
        "#!/bin/sh\ndd if=/dev/zero bs=65536 count=2 2>/dev/null | tr '\\0' x\n",
    )
    listing = fix.root / "stack.yml"
    listing.write_text("easyconfigs: []\n")
    with open("/dev/full", "wb") as full:
        result = subprocess.run(
            [bin_path("eb-pipeline"), "check", "--list", str(listing), "--check-from-commit"],
            stdout=full,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
            env=clean_env(site_env(fix), strip_pipeline_vars=True),
            check=False,
        )
    assert result.returncode == 1, result.stderr
    assert b"cannot write stdout:" in result.stderr


def test_gap_and_shadow_keep_eb_stack_outputs(site_factory):
    fix = gap_site(site_factory)
    out_dir = fix.root / "gap-report"
    result = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel"},
    )
    assert result.returncode == 0, result.stderr
    assert fix.calls("gap") == (
        "stack gap --site /local/cpu/modules/all --site /local/gpu/modules/all "
        "--installed /base/cpu --installed /base/accel --installed /base/gpu "
        "--easyconfigs /recipes/local --easyconfigs /recipes/extra "
        f"--generation 2026.1 --out-dir {out_dir}\n"
        "stack shadow --easyconfigs /recipes/local --easyconfigs /recipes/extra "
        "--base /base/cpu --base /base/accel --base /base/gpu --json\n"
    )
    assert result.stdout == (
        "site=1 in-stack=0 filtered=0 open-layer=0 recipe=1 "
        f"open-easyconfigs=0 no-recipe=0 excluded=0 out={out_dir}\n"
    )
    assert (out_dir / "shadow.json").read_text(encoding="utf-8") == (
        '{"hits":[],"recipes":1,"base_names":2,"same":0,"different":0,"unversioned":0}\n'
    )
    assert (out_dir / "gap.tsv").is_file()
    assert (out_dir / "roots.txt").is_file()
    assert (out_dir / "gap.stderr.log").read_text(encoding="utf-8") == "gap warning\n"
    assert (out_dir / "shadow.stderr.log").read_text(encoding="utf-8") == "shadow warning\n"


def test_plain_check_starts_no_gap_and_options_require_each_other(site_factory):
    fix = gap_site(site_factory)
    plain = site_cli(fix, ["check", "--site", fix.site])
    assert plain.returncode == 0, plain.stderr
    assert plain.stdout == ""
    assert plain.stderr == "INFO [check] t: site file is valid\n"
    assert fix.calls("gap") == ""
    out_dir = fix.root / "gap-report"
    no_generation = site_cli(
        fix, ["check", "--site", fix.site, "--gap-out", out_dir]
    )
    assert_usage(no_generation, "--gap-out requires --generation")
    no_out = site_cli(
        fix, ["check", "--site", fix.site, "--generation", "2026.1"]
    )
    assert_usage(no_out, "--generation requires --gap-out")
    shadow_only = site_cli(fix, ["check", "--site", fix.site, "--shadow"])
    assert_usage(shadow_only, "--shadow requires --gap-out")


@pytest.mark.parametrize("generation", ["   ", "2026.1\n2026.2"])
def test_gap_rejects_empty_or_control_generations_before_reading(tmp_path, generation):
    result = cli(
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
    assert result.returncode == 2, result.stderr
    assert "--generation must be non-empty and contain no control characters" in result.stderr
    assert not (tmp_path / "not-written").exists()


def test_gap_missing_binary_shadow_failure_signal_and_early_stop(site_factory):
    fix = gap_site(site_factory)
    out_dir = fix.root / "gap-report"
    text = fix.site.read_text(encoding="utf-8")
    text += f'\n[site.tools.eb_stack]\nbin = "{fix.root}/missing-eb-stack"\n'
    fix.site.write_text(text)
    missing = site_cli(
        fix,
        ["check", "--site", fix.site, "--gap-out", out_dir, "--generation", "2026.1"],
        env={"GAP_BASE": "/base/accel"},
    )
    assert missing.returncode == 2, missing.stderr
    assert "cannot run" in missing.stderr
    text = text.replace(
        f'\n[site.tools.eb_stack]\nbin = "{fix.root}/missing-eb-stack"\n',
        "",
        1,
    )
    fix.site.write_text(text)
    shadow_fail = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_SHADOW_EXIT": "1"},
    )
    assert shadow_fail.returncode == 1, shadow_fail.stderr
    assert (out_dir / "shadow.json").is_file()
    assert "stack shadow" in shadow_fail.stderr
    assert "exited 1" in shadow_fail.stderr
    signalled = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_SHADOW_SIGNAL": "TERM"},
    )
    assert signalled.returncode == 143, signalled.stderr
    assert (out_dir / "shadow.json").is_file()
    stopped = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
        env={"GAP_BASE": "/base/accel", "STUB_GAP_EXIT": "2"},
    )
    assert stopped.returncode == 2, stopped.stderr
    assert fix.calls("gap").splitlines()[-1].startswith("stack gap")
    assert "stack shadow" not in fix.calls("gap").splitlines()[-1]


def test_shadow_refuses_invalid_json(site_factory):
    fix = site_factory(
        """
[shards]
enabled = false
easyconfigs = ["/recipes/local"]
installed_modules_dirs = ["/base/cpu"]
"""
    )
    write_exec(
        fix.stubs / "eb-stack",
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
    out_dir = fix.root / "gap-report"
    result = site_cli(
        fix,
        [
            "check",
            "--site",
            fix.site,
            "--gap-out",
            out_dir,
            "--generation",
            "2026.1",
            "--shadow",
        ],
    )
    assert result.returncode == 1, result.stderr
    assert "eb-stack stack shadow wrote invalid JSON" in result.stderr
    assert not (out_dir / "shadow.json").exists()
    assert "stack shadow --easyconfigs /recipes/local --base /base/cpu --json" in fix.calls("gap")


# --- plan ---


def test_plan_is_deterministic_and_lists_phases_in_order(tmp_path):
    listing = tmp_path / "l.txt"
    listing.write_text("Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb --rebuild\n")
    args = [
        "plan",
        "--site",
        template_path("eessi-site"),
        "--list",
        listing,
        "--target",
        "gpu-a",
        "--build-type",
        "production",
        "--run-id",
        "r1",
    ]
    first = cli(args)
    second = cli(args)
    assert first.returncode == 0, first.stderr
    assert first.stderr == ""
    assert first.stdout == second.stdout
    plan = json.loads(first.stdout)
    assert plan["kind"] == "plan"
    assert plan["schema_version"] == 1
    assert phase_names(plan) == CORE_PHASES
    assert "--gpus-per-node=4" in argv_of(phase(plan, "build")["commands"][0])
    assert '"bash","-c"' not in first.stdout
    assert '"sh","-c"' not in first.stdout
    closed = _closed([str(item) for item in args])
    assert closed.returncode == 0, closed.stderr


def test_plan_shows_job_id_placeholder_footprint_and_log_dir(tmp_path):
    listing = tmp_path / "l.txt"
    listing.write_text("Foo-1.0-foss-2025a.eb\n")
    plan = plan_ok(template_path("eessi-site"), listing, "cpu-a")
    admission = " ".join(argv_of(phase(plan, "admission")["commands"][0]))
    assert "${SLURM_JOB_ID}" in admission
    assert "150000" in admission
    assert plan["log_dir"].endswith("/<log-stamp>/cpu-a")


def test_workstation_plan_has_no_scheduler_command(tmp_path):
    listing = tmp_path / "l.txt"
    listing.write_text("Foo-1.0-foss-2025a.eb\n")
    plan = plan_ok(template_path("workstation"), listing, "cpu")
    assert "build" in phase_names(plan)
    for item in plan["phases"]:
        for command in item["commands"]:
            assert not any(
                word.endswith("srun") or word in {"sbatch", "salloc"} for word in argv_of(command)
            )


def test_plan_zero_one_site_keeps_install_path_and_rebuild(tmp_path):
    site, listing = materialize(tmp_path, MINIMAL, "Foo-1.0-foss-2025a.eb --rebuild\n")
    plan = plan_ok(site, listing, "other")
    assert "deselected" not in plan
    assert phase_names(plan) == CORE_PHASES
    env = phase(plan, "build")["env"]
    assert env["EASYBUILD_INSTALLPATH"] == "/opt/eb"
    assert "EASYBUILD_INSTALLPATH_SOFTWARE" not in env
    command = phase(plan, "build")["commands"][0]
    assert "--rebuild" in argv_of(command)
    assert "env" not in command
    assert plan["lines"] == 1


def test_keep_failed_forces_the_basic_output_style(tmp_path):
    for scheduler_env in ("", '[scheduler.env]\nEASYBUILD_OUTPUT_STYLE = "rich"\n'):
        directory = tmp_path / str(len(scheduler_env))
        directory.mkdir()
        site, listing = materialize(
            directory,
            f"{MINIMAL}{scheduler_env}[logs]\nkeep_failed = true\n",
            "Foo-1.0-foss-2025a.eb\n",
        )
        plan = plan_ok(site, listing, "other")
        commands = phase(plan, "build")["commands"]
        assert commands[1]["name"] == "keep-failed:Foo-1.0-foss-2025a"
        assert commands[1]["env"]["EASYBUILD_OUTPUT_STYLE"] == "basic"
        assert "env" not in commands[0]


@pytest.mark.parametrize(
    ("option", "value"),
    [("--build-type", ""), ("--build-type", "\n"), ("--run-id", ""), ("--run-id", "\r")],
)
def test_plan_refuses_empty_or_control_run_labels(tmp_path, option, value):
    site, listing = materialize(tmp_path, MINIMAL, "Foo-1.0-foss-2025a.eb\n")
    args = ["plan", "--site", site, "--list", listing, "--target", "other"]
    if option != "--build-type":
        args.extend(["--build-type", "production"])
    args.extend([option, value])
    result = cli(args)
    assert_usage(result, f"{option} must be non-empty and contain no control characters")


def test_plan_refuses_a_bad_log_stamp_and_an_empty_list(tmp_path):
    site, listing = materialize(tmp_path, MINIMAL, "Foo-1.0-foss-2025a.eb\n")
    bad = plan_run(site, listing, "other", "--log-stamp", "yesterday")
    assert_usage(bad, "--log-stamp `yesterday` is not a UTC time as YYYYMMDD_HHMMSS")
    listing.write_text("")
    empty = plan_run(site, listing, "other")
    assert_usage(empty, "holds no lines")
    stamped = tmp_path / "stamped.txt"
    stamped.write_text("Foo-1.0-foss-2025a.eb\n")
    plan = plan_ok(site, stamped, "other", "--log-stamp", "20260101_000000", "--run-id", "run-a")
    assert plan["log_dir"].endswith("/20260101_000000/other")
    assert plan["run_id"] == "run-a"


def test_plan_out_aliases_inputs_and_otherwise_matches_stdout(tmp_path):
    site = tmp_path / "site.toml"
    listing = tmp_path / "build.list"
    site_bytes = b"keep site bytes\n"
    list_bytes = b"keep list bytes\n"
    site.write_bytes(site_bytes)
    listing.write_bytes(list_bytes)
    for output, expected in ((site, "--site"), (listing, "--list")):
        result = cli(
            [
                "plan",
                "--site",
                site,
                "--list",
                listing,
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--out",
                output,
            ]
        )
        assert result.returncode == 2, result.stderr
        assert result.stdout == ""
        assert f"{expected} and --out must name different files" in result.stderr
        assert site.read_bytes() == site_bytes
        assert listing.read_bytes() == list_bytes
    site.write_text(MINIMAL)
    listing.write_text("Foo-1.0-foss-2025a.eb\n")
    out = tmp_path / "plan.json"
    written = plan_run(site, listing, "other", "--out", out)
    assert written.returncode == 0, written.stderr
    assert written.stdout == ""
    printed = plan_run(site, listing, "other")
    assert out.read_text(encoding="utf-8") == printed.stdout
    alias = tmp_path / "alias.json"
    alias.symlink_to(listing)
    aliased = plan_run(site, listing, "other", "--out", alias)
    assert aliased.returncode == 2, aliased.stderr
    assert "--list and --out must name different files" in aliased.stderr
    assert listing.read_text(encoding="utf-8") == "Foo-1.0-foss-2025a.eb\n"


def test_plan_refuses_a_list_path_that_json_cannot_represent(tmp_path):
    site = tmp_path / "site.toml"
    site.write_text(MINIMAL)
    listing = tmp_path / os.fsdecode(b"list-\xff.txt")
    listing.write_bytes(b"Foo-1.0.eb\n")
    result = run_bin_bytes(
        "eb-pipeline",
        [
            "plan",
            "--site",
            site,
            "--list",
            listing,
            "--target",
            "other",
            "--build-type",
            "production",
        ],
    )
    assert result.returncode == 2
    assert result.stdout == b""
    assert result.stderr == (
        b"ERROR [main] -: --list path is not valid UTF-8 and cannot be represented in JSON\n"
    )


def test_plan_expands_a_shard_plan_and_refuses_one_without_units(tmp_path):
    listing = tmp_path / "l.txt"
    listing.write_text("Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\n")
    shards = tmp_path / "shards"
    shards.mkdir()
    (shards / "prelude.list").write_text("Zed-1.0-foss-2025a.eb\n")
    (shards / "shard-01.list").write_text("Foo-1.0-foss-2025a.eb\n")
    (shards / "shard-02.list").write_text("Bar-2.0-foss-2025a.eb\n")
    (shards / "plan.json").write_text(
        '{"prelude":{"file":"prelude.list","inode_footprint":7},'
        '"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},'
        '{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}'
    )
    plan = plan_ok(
        template_path("eessi-site"),
        listing,
        "cpu-a",
        "--shard-plan",
        shards,
    )
    assert phase(plan, "shard")["status"] == "reused"
    admission = phase(plan, "admission")["commands"]
    assert len(admission) == 3
    assert "7" in argv_of(admission[0])
    assert "222" in argv_of(admission[2])
    assert build_names(plan) == [
        "build:Zed-1.0-foss-2025a",
        "build:Foo-1.0-foss-2025a",
        "build:Bar-2.0-foss-2025a",
    ]
    empty = tmp_path / "empty-shards"
    empty.mkdir()
    (empty / "plan.json").write_text('{"shards":[]}\n')
    for command in ("plan", "run"):
        args = [
            command,
            "--site",
            template_path("eessi-site"),
            "--list",
            listing,
            "--target",
            "cpu-a",
            "--build-type",
            "production",
            "--shard-plan",
            empty,
        ]
        if command == "run":
            args.append("--dry-run")
        result = cli(args)
        assert result.returncode == 1, result.stderr
        assert result.stdout == ""
        assert result.stderr == f"ERROR [main] -: {empty / 'plan.json'} contains no build units\n"


def test_plan_target_selectors(tmp_path):
    none_site = with_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "other"\nwhen_absent = "none"\n'
    )
    site, listing = materialize(tmp_path, none_site, SELECT_LIST)
    selected = plan_ok(site, listing, "other")
    assert build_names(selected) == ["build:B-1.0", "build:C-1.0"]
    assert [item["easyconfig"] for item in selected["deselected"]] == [
        "A-1.0.eb",
        "D-1.0.eb",
        "E-1.0.eb",
    ]
    assert "--only-targets=other" in argv_of(phase(selected, "build")["commands"][0])
    strip_site = with_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "other"\nstrip = true\n'
    )
    site.write_text(strip_site)
    stripped = plan_ok(site, listing, "other")
    assert build_names(stripped) == ["build:A-1.0", "build:B-1.0", "build:C-1.0"]
    for command in phase(stripped, "build")["commands"]:
        assert not any("--only-targets" in word for word in argv_of(command))
    assert "--rebuild" in argv_of(phase(stripped, "build")["commands"][2])
    grouped = with_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "other"\n'
        'aliases = ["site"]\nexclude_option = "--not-targets"\nstrip = true\n'
    )
    group_list = (
        "A-1.0.eb\n"
        "B-1.0.eb --only-targets=site\n"
        "C-1.0.eb --only-targets=x\n"
        "D-1.0.eb --not-targets=other\n"
        "E-1.0.eb --only-targets=site --not-targets site\n"
        "F-1.0.eb --only-targets=other --not-targets=x --rebuild\n"
    )
    listing.write_text(group_list)
    site.write_text(grouped)
    groups = plan_ok(site, listing, "other")
    assert build_names(groups) == ["build:A-1.0", "build:B-1.0", "build:F-1.0"]
    for command in phase(groups, "build")["commands"]:
        assert not any("-targets" in word for word in argv_of(command))
    assert "--rebuild" in argv_of(phase(groups, "build")["commands"][2])
    assert groups["selected"] == 3
    assert len(groups["deselected"]) == 3
    plus = with_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "other"\n'
        'separator = "+"\nwhen_absent = "none"\n'
    )
    listing.write_text("A-1.0.eb --only-targets=x+other\nB-1.0.eb --only-targets=x,other\n")
    site.write_text(plus)
    assert build_names(plan_ok(site, listing, "other")) == ["build:A-1.0"]


def test_plan_refuses_a_selector_without_a_value_and_a_bare_option_name(tmp_path):
    site, listing = materialize(
        tmp_path,
        with_target(
            '[targets.select]\noption = "--only-targets"\nvalue = "other"\n'
            'when_absent = "all"\nstrip = true\n'
        ),
        "Bad-1.0.eb --only-targets --rebuild\n",
    )
    result = plan_run(site, listing, "other")
    assert result.returncode == 2
    assert result.stdout == ""
    assert result.stderr == (
        "ERROR [main] -: selector option `--only-targets` needs a value "
        "in `Bad-1.0.eb --only-targets --rebuild`\n"
    )
    for option in ("for", "-for"):
        site.write_text(with_target(f'[targets.select]\noption = "{option}"\nvalue = "o"\n'))
        checked = cli(["check", "--site", site])
        assert checked.returncode == 2, option
        assert "select.option" in checked.stderr
        assert "write `--for`" in checked.stderr


def test_plan_shards_refuse_a_line_whose_words_are_not_its_arguments(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL + '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n',
        'Foo-1.0.eb --comment="a b"\n',
    )
    result = plan_run(site, listing, "other")
    assert_usage(result, "stack shard reads words split on white space")


def test_plan_native_job_dir_module_exec_and_inventory(tmp_path):
    job_site = MINIMAL.replace(
        'build_path = "/scratch/x/build"',
        'job_dir = "/local/{user}.{job}"\nbuild_path = "{job_dir}/build/{target}"',
    ).replace('tmp = "/scratch/x/tmp"', 'tmp = "{job_dir}/tmp"')
    job_site = job_site.replace("init = []", 'init = ["EESSI/2026.06"]')
    site, listing = materialize(tmp_path, job_site, "Foo-1.0-foss-2025a.eb\n")
    plan = plan_ok(site, listing, "other")
    env = phase(plan, "build")["env"]
    assert env["EASYBUILD_BUILDPATH"] == "{job_dir}/build/other"
    assert env["EASYBUILD_TMPDIR"] == "{job_dir}/tmp"
    assert env["EB_PIPELINE_JOB_DIR"] == "/local/{user}.{job}"
    for command in phase(plan, "build")["commands"]:
        argv = argv_of(command)
        index = next(i for i in range(len(argv) - 1) if argv[i : i + 2] == ["exec", "job-dir"])
        assert argv[:2] == ["/opt/slurm/bin/srun", "--job-name=t-production-build"], argv
        assert argv[index + 2] == "--", argv
        assert argv[index + 4 : index + 7] == ["exec", "modules", "--"], argv
        assert "bash" not in argv
        assert "-c" not in argv[index:]
    plain_site, plain_list = materialize(
        tmp_path / "plain", MINIMAL, "Foo-1.0-foss-2025a.eb\n"
    )
    plain = plan_ok(plain_site, plain_list, "other")
    assert "job-dir" not in argv_of(phase(plain, "build")["commands"][0])
    inventory = MINIMAL + '[inventory]\nenabled = true\nout_dir = "/opt/eb/inventory"\n'
    site.write_text(inventory)
    inventoried = plan_ok(site, listing, "other")
    assert "inventory" in phase_names(inventoried)
    inventory_argv = argv_of(phase(inventoried, "inventory")["commands"][0])
    assert "eb-where" in inventory_argv
    assert "emit" in inventory_argv
    assert "--out-dir" in inventory_argv
    assert "/opt/eb/inventory" in inventory_argv


def test_native_commands_dispatch_env_and_usage():
    missing_job = cli(["exec", "job-dir", "--", "true"], env={"SLURM_JOB_ID": None})
    assert missing_job.returncode == 1
    assert (
        "SLURM_JOB_ID is not set, so filesystems.job_dir names no directory" in missing_job.stderr
    )
    module = cli(["exec", "modules"])
    assert module.returncode == 2
    assert module.stdout == ""
    short = cli(["exec", "rebuild"])
    assert short.returncode == 2
    assert short.stdout == ""
    env0 = run_bin_bytes(
        "eb-pipeline",
        ["__env0"],
        env={"SCHEMA_PLAN_MARK": "zig-env0"},
    )
    assert env0.returncode == 0, env0.stderr
    assert b"SCHEMA_PLAN_MARK=zig-env0\0" in env0.stdout
    inventory = cli(["__inventory-emit", "--scope", "sideways"])
    assert inventory.returncode == 2
    assert "invalid --scope `sideways`" in inventory.stderr


def test_exec_rebuild_picks_staged_or_plain_from_the_module_file(tmp_path):
    base = tmp_path / "all" / "Foo" / "1.0"
    mode = tmp_path / "Foo-1.0.rebuild-mode"
    args = [
        "exec",
        "rebuild",
        "--module",
        str(base),
        "--mode-file",
        str(mode),
        "--staged",
        "3",
        "--",
        "printf",
        "%s|",
        "staged arg",
        "printf",
        "%s|",
        "plain arg",
    ]

    def run():
        result = cli(args)
        assert result.returncode == 0, result.stderr
        return result.stdout, mode.read_text(encoding="utf-8")

    assert run() == ("plain arg|", "plain\n")
    base.parent.mkdir(parents=True)
    Path(f"{base}.lua").write_text("-- module\n")
    assert run() == ("staged arg|", "staged\n")


def test_plan_rebuild_dispatch_is_native_for_an_easystack(tmp_path):
    module = tmp_path / "install" / "modules" / "all" / "pigz" / "2.8-GCCcore-15.2.0.lua"
    module.parent.mkdir(parents=True)
    module.write_text("-- module\n")
    site = easystack_site(tmp_path)
    plan = plan_ok(site, EB_STACK_FIXTURES / "rebuild-set.yml", "cpu")
    assert plan["lines"] == 1
    assert build_tails(plan) == [
        ("build:pigz-2.8-GCCcore-15.2.0", ["pigz-2.8-GCCcore-15.2.0.eb", "--rebuild"])
    ]
    argv = argv_of(phase(plan, "build")["commands"][0])
    assert argv[1:3] == ["exec", "rebuild"], argv
    assert argv[9] == "--", argv
    assert argv[10:12] == ["eb-staged-rebuild", "run"], argv


def test_easystack_options_keep_order_and_easybuild_bare_flags(tmp_path):
    site = easystack_site(tmp_path)
    ordered = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack.yml", "cpu")
    want = [
        ("Autoconf-2.72-GCCcore-15.2.0", ""),
        ("M4-1.4.20-GCCcore-15.2.0", ""),
        ("Perl-5.42.0-GCCcore-15.2.0", ""),
        ("pigz-2.8-GCCcore-15.2.0", "--rebuild"),
    ]
    got = build_tails(ordered)
    assert len(got) == len(want)
    for (name, words), (stem, option) in zip(got, want):
        assert name == f"build:{stem}"
        expected = [f"{stem}.eb"]
        if option:
            expected.append(option)
        assert words == expected
    pigz = command_named(ordered, "build", "build:pigz-2.8-GCCcore-15.2.0")
    assert argv_of(pigz)[1:3] == ["exec", "rebuild"], argv_of(pigz)
    assert "eb" in argv_of(pigz)
    options = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack-options.yml", "cpu")
    rendered = [" ".join(words) for _name, words in build_tails(options)]
    assert rendered == [
        "Autoconf-2.72-GCCcore-15.2.0.eb",
        "M4-1.4.20-GCCcore-15.2.0.eb",
        "Perl-5.42.0-GCCcore-15.2.0.eb --accept-eula-for=A,B",
        "pigz-2.8-GCCcore-15.2.0.eb --cuda-compute-capabilities=8.0 --parallel=4 --rebuild",
    ]
    module = tmp_path / "install" / "modules" / "all" / "pigz" / "2.8-GCCcore-15.2.0.lua"
    module.parent.mkdir(parents=True)
    module.write_text("-- module\n")
    one = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack-one.yml", "cpu")
    one_argv = argv_of(command_named(one, "build", "build:pigz-2.8-GCCcore-15.2.0"))
    assert one_argv[10:12] == ["eb-staged-rebuild", "run"], one_argv
    assert one_argv[-3:] == ["pigz-2.8-GCCcore-15.2.0.eb", "--parallel", "--rebuild"]


def test_solve_build_lists_are_already_build_lists(tmp_path):
    site = easystack_site(tmp_path)
    paths = build_tails(plan_ok(site, EB_STACK_FIXTURES / "solve.build.list", "cpu"))
    names = build_tails(plan_ok(site, EB_STACK_FIXTURES / "solve.jenkins.list", "cpu"))
    stems = [f"{name} {len(words)}" for name, words in paths]
    assert stems == [
        "build:M4-1.4.20-GCCcore-15.2.0 1",
        "build:Perl-5.42.0-GCCcore-15.2.0 1",
        "build:Autoconf-2.72-GCCcore-15.2.0 1",
        "build:pigz-2.8-GCCcore-15.2.0 1",
    ]
    assert [f"{name} {len(words)}" for name, words in names] == stems
    assert paths[0][1][0].startswith("/cvmfs/")


def test_stack_shard_reads_easystack_lines(tmp_path):
    site = easystack_site(tmp_path)
    site.write_text(site.read_text(encoding="utf-8") + '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack.yml", "cpu")
    argv = argv_of(phase(plan, "shard")["commands"][0])
    listing = argv[argv.index("--build-list") + 1]
    assert listing == f"{tmp_path}/logs/<log-stamp>/cpu/easystack-cpu.list"
    selected_site = easystack_site(
        tmp_path / "selected",
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\n',
    )
    selected_site.write_text(
        selected_site.read_text(encoding="utf-8") + '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n'
    )
    selected = plan_ok(selected_site, EB_STACK_FIXTURES / "stack-easystack.yml", "cpu")
    selected_argv = argv_of(phase(selected, "shard")["commands"][0])
    selected_list = selected_argv[selected_argv.index("--build-list") + 1]
    assert selected_list.endswith("/selected-cpu.list")


def test_shard_phase_reads_planning_paths_through_shard_paths(tmp_path):
    site = easystack_site(tmp_path)
    site.write_text(
        site.read_text(encoding="utf-8")
        + "[shards]\ncount = 2\nplanning_robot_paths = true\n"
        'planning_module_dirs = ["${SW}/modules/all"]\n'
        'planning_modulepath_match = ["*/2026.06/*"]\n'
    )
    plan = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack.yml", "cpu")
    argv = argv_of(phase(plan, "shard")["commands"][0])
    at = argv.index("shard-paths")
    assert argv[at - 1] == "exec"
    end = argv.index("--")
    assert argv[at + 1 : end] == [
        "--modulepath-match=*/2026.06/*",
        "--module-dir=${SW}/modules/all",
        "--robot-paths",
    ]
    assert argv[end + 2 : end + 4] == ["stack", "shard"]


def test_shard_phase_prepares_commit_pins_first(tmp_path):
    site = easystack_site(tmp_path)
    site.write_text(
        site.read_text(encoding="utf-8")
        + "[shards]\ncount = 2\n"
        'easyconfigs = ["/opt/ec"]\n'
        'easyconfigs_repo = "/c/ec.git"\n'
        'easyconfigs_url = "https://mirror/ec.git"\n'
        'git = "/usr/bin/git"\n'
        'easyconfigs_fallback_urls = ["https://up/ec.git"]\n'
        "planning_robot_paths = true\n"
    )
    plan = plan_ok(site, EB_STACK_FIXTURES / "stack-easystack.yml", "cpu")
    argv = argv_of(phase(plan, "shard")["commands"][0])
    at = argv.index("commit-pins")
    end = at + argv[at:].index("--")
    assert argv[at + 1 : end - 1] == [
        "--git=/usr/bin/git",
        "--repo=/c/ec.git",
        "--url=https://mirror/ec.git",
        "--fallback-url=https://up/ec.git",
        "--branch=develop",
    ]
    assert argv[end - 1].startswith("--list=") and argv[end - 1].endswith("easystack-cpu.list")
    assert argv[end + 2 : end + 4] == ["exec", "shard-paths"]
    assert "--build-robot-paths" in argv


def test_easystack_parse_errors_name_the_file_line_and_column(tmp_path):
    site = easystack_site(tmp_path)
    listing = tmp_path / "input.yml"
    prefix = f"ERROR [main] -: easystack {listing}:"

    def plan_error(payload: bytes) -> str:
        listing.write_bytes(payload)
        result = plan_run(site, listing, "cpu")
        assert result.returncode == 2, result.stderr
        assert result.stdout == ""
        return result.stderr

    listing.write_text(
        "easyconfigs:\n  - pigz-2.8-GCCcore-15.2.0.eb\n"
        "  - zlib-1.3.1-GCCcore-15.2.0.eb:\n      option:\n        rebuild: true\n"
    )
    named = plan_run(site, listing, "cpu")
    assert named.returncode == 2
    assert (
        f"easystack {listing}: entry 2: zlib-1.3.1-GCCcore-15.2.0.eb: "
        "only `options` can follow the name, not option"
    ) in named.stderr
    malformed = plan_error(b"easyconfigs:\n  - x.eb:\n      options:\n        rebuild: [\n")
    assert malformed.startswith(f"{prefix}5:1:")
    tab = plan_error(b"easyconfigs:\n\t- x.eb\n")
    assert tab.startswith(f"{prefix}2:1:")
    duplicate = plan_error(b"easyconfigs:\n  - x.eb\neasyconfigs:\n  - y.eb\n")
    assert duplicate.startswith(f"{prefix}3:1: duplicate entry")
    nested = plan_error(
        b"easyconfigs:\n  - First-1.0.eb:\n      options:\n        rebuild: true\n"
        b"  - Second-2.0.eb:\n      options:\n        rebuild: true\n        rebuild: false\n"
    )
    assert nested == (
        f'{prefix}8:9: easyconfigs[1].Second-2.0.eb.options: duplicate entry with key "rebuild"\n'
    )
    crlf = plan_error(b"easyconfigs:\r\n  - x.eb:\r\n      options:\r\n        rebuild: [\r\n")
    assert crlf.startswith(f"{prefix}5:1:")
    non_utf8 = plan_error(b"easyconfigs:\n  - bad-\xff.eb\n")
    assert non_utf8 == f"{prefix}2:9: input is not valid UTF-8\n"


def test_valid_easystack_encodings_keep_plan_bytes(tmp_path):
    site = easystack_site(tmp_path)
    listing = tmp_path / "input.yml"
    outputs = []
    for payload in (
        b"easyconfigs:\n  - x.eb\n",
        b"easyconfigs:\r\n  - x.eb\r\n",
        b"\xef\xbb\xbfeasyconfigs:\n  - x.eb\n",
    ):
        listing.write_bytes(payload)
        result = plan_run(site, listing, "cpu")
        assert result.returncode == 0, result.stderr
        assert result.stderr == ""
        outputs.append(result.stdout)
    assert outputs[1] == outputs[0]
    assert outputs[2] == outputs[0]


def _package_fixture(root: Path, origin: str, package: str, recipe: str):
    stubs = root / "stubs"
    bundle = root / "bundle"
    recipe_dir = bundle / "easyconfigs" / "d" / "demo"
    recipe_dir.mkdir(parents=True)
    stubs.mkdir()
    write_exec(stubs / "eb", '#!/bin/sh\necho "$*" >> "$STUB_DIR/eb.calls"\n')
    write_exec(stubs / "pip", '#!/bin/sh\necho "$*" >> "$STUB_DIR/pip.calls"\n')
    write_exec(stubs / "Rscript", '#!/bin/sh\necho "$*" >> "$STUB_DIR/r.calls"\n')
    lmod = root / "lmod"
    write_exec(
        lmod,
        "#!/bin/sh\n"
        "shift\n"
        "printf '%s\\n' \"$*\" >> \"$STUB_DIR/module.calls\"\n"
        "echo '{\"env\":{},\"unset\":{},\"_mlstatus\":true}'\n",
    )
    manifest = f'{{"schema_version":1,"origin":"{origin}","package":{{"name":"{package}"}}}}'
    (bundle / "package.plan.json").write_text(manifest)
    (recipe_dir / recipe).write_text("# generated\n")
    site = root / "site.toml"
    site.write_text(
        f"""\
schema_version = 1
kind = "site"
[site]
name = "package-plan-test"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{root}/scratch"
tmp = "{root}/tmp"
build_path = "{root}/build"
install_root = "{root}/install"
log_root = "{root}/logs"
[modules]
init = []
lmod_cmd = "{lmod}"
"""
    )
    env = {
        "PATH": f"{stubs}{os.pathsep}{os.environ.get('PATH', '')}",
        "STUB_DIR": str(root),
    }
    return site, bundle, manifest, env


def test_package_plan_records_the_manifest_digest_and_verification(tmp_path):
    site, bundle, manifest, env = _package_fixture(
        tmp_path, "pypi", "demo", "demo-1.0-GCCcore-15.2.0.eb"
    )
    refused = cli(
        [
            "plan",
            "--site",
            site,
            "--list",
            tmp_path / "missing.txt",
            "--package-plan",
            bundle,
            "--target",
            "cpu",
            "--build-type",
            "production",
        ]
    )
    assert_usage(refused, "--list cannot be used with --package-plan")
    verify_alone = cli(
        [
            "plan",
            "--site",
            site,
            "--list",
            tmp_path / "missing.txt",
            "--verify-package-plan",
            "--target",
            "cpu",
            "--build-type",
            "production",
        ]
    )
    assert_usage(verify_alone, "--verify-package-plan requires --package-plan")
    result = cli(
        [
            "plan",
            "--site",
            site,
            "--package-plan",
            bundle,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "package-plan",
            "--log-stamp",
            "20261117_120000",
        ],
        env=env,
    )
    assert result.returncode == 0, result.stderr
    plan = json.loads(result.stdout)
    assert plan["package_plan_digest"] == hashlib.sha256(manifest.encode()).hexdigest()
    build_argv = argv_of(phase(plan, "build")["commands"][0])
    assert any(word.endswith("demo-1.0-GCCcore-15.2.0.eb") for word in build_argv)
    assert any(word == f"--robot={bundle / 'easyconfigs'}" for word in build_argv)
    verification = phase(plan, "verification")
    assert verification["status"] == "not configured"
    assert verification["reason"] == "not requested"
    cran_root = tmp_path / "cran"
    cran_root.mkdir()
    cran_site, cran_bundle, _manifest, cran_env = _package_fixture(
        cran_root, "cran", "DemoR", "DemoR-2.0-GCCcore-15.2.0.eb"
    )
    cran = cli(
        [
            "plan",
            "--site",
            cran_site,
            "--package-plan",
            cran_bundle,
            "--verify-package-plan",
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "package-plan",
            "--log-stamp",
            "20261117_120000",
        ],
        env=cran_env,
    )
    assert cran.returncode == 0, cran.stderr
    cran_plan = json.loads(cran.stdout)
    cran_argv = argv_of(phase(cran_plan, "verification")["commands"][0])
    assert "Rscript" in cran_argv
    assert "DemoR" in cran_argv
    assert any("package_dependencies" in word for word in cran_argv)
    assert "exec" in cran_argv and "modules" in cran_argv
    result_path = tmp_path / "result.json"
    ran = cli(
        [
            "run",
            "--site",
            site,
            "--package-plan",
            bundle,
            "--verify-package-plan",
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "package-plan",
            "--log-stamp",
            "20261117_120000",
            "--result",
            result_path,
        ],
        env=env,
    )
    assert ran.returncode == 0, ran.stderr
    assert (tmp_path / "pip.calls").read_text(encoding="utf-8") == "check\n"
    modules = (tmp_path / "module.calls").read_text(encoding="utf-8")
    assert "load demo/1.0-GCCcore-15.2.0" in modules.splitlines()
    recorded = json.loads(result_path.read_text(encoding="utf-8"))
    assert recorded["exit_code"] == 0
    verification_phase = next(item for item in recorded["phases"] if item["name"] == "verification")
    assert verification_phase["status"] == "ok"
    assert recorded["package_plan_digest"]


def test_default_list_plan_bytes_match_the_native_digest(tmp_path):
    site = tmp_path / "site.toml"
    listing = tmp_path / "list.txt"
    site.write_bytes(template_path("small-cluster").read_bytes())
    listing.write_text("Foo-1.0-GCCcore-15.2.0.eb\nBar-2.0-GCCcore-15.2.0.eb --rebuild\n")
    result = cli(
        [
            "plan",
            "--site",
            site,
            "--list",
            listing,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "stable",
            "--log-stamp",
            "20261117_120000",
        ]
    )
    assert result.returncode == 0, result.stderr
    exe = os.path.realpath(bin_path("eb-pipeline"))
    normalized = result.stdout.replace(exe, "/usr/bin/eb-pipeline")
    invoked = str(bin_path("eb-pipeline"))
    if invoked != exe:
        normalized = normalized.replace(invoked, "/usr/bin/eb-pipeline")
    normalized = normalized.replace(str(tmp_path), "/tmp/eb-pipeline-default")
    real = os.path.realpath(tmp_path)
    if real != str(tmp_path):
        normalized = normalized.replace(real, "/tmp/eb-pipeline-default")
    assert '"bash","-c"' not in normalized
    assert '"sh","-c"' not in normalized
    assert hashlib.sha256(normalized.encode()).hexdigest() == NATIVE_LIST_PLAN_SHA256


def _offline_site(
    root: Path,
    *,
    wrapper: bool = False,
    easyconfigs: bool = True,
    source_paths: bool = True,
    prefetch: bool = True,
) -> Path:
    (root / "easyconfigs").mkdir(parents=True, exist_ok=True)
    foreign = root / "pyproject.toml"
    foreign.write_text("[project]\nname='demo'\nversion='1'\n")
    wrapper_line = f'offline_wrapper = ["{root / "offline"}"]\n' if wrapper else ""
    easy_line = f'easyconfigs = ["{root / "easyconfigs"}"]\n' if easyconfigs else ""
    source_line = f'source_paths = ["{root / "sources"}"]\n' if source_paths else ""
    prefetch_line = "" if prefetch else "prefetch = false\n"
    site = root / "site.toml"
    site.write_text(
        f"""\
schema_version = 1
kind = "site"
[site]
name = "offline"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{root}/scratch"
tmp = "{root}/tmp"
build_path = "{root}/build"
{source_line}install_root = "{root}/install"
log_root = "{root}/logs"
[modules]
init = []
[sources]
enabled = true
{prefetch_line}{easy_line}{wrapper_line}[[sources.foreign]]
source = "{foreign}"
format = "pypi"
toolchain = "foss/2026.1"
"""
    )
    return site


def test_plan_offline_bundle_and_require_offline(tmp_path):
    listing = tmp_path / "build.list"
    listing.write_text("Foo-1.0.eb\n")
    bare = _offline_site(tmp_path / "bare")
    needs_bundle = plan_run(bare, listing, "cpu", "--require-offline")
    assert_usage(needs_bundle, "--require-offline requires --offline-bundle")
    no_prefetch = _offline_site(tmp_path / "prefetch", prefetch=False)
    prefetch = plan_run(no_prefetch, listing, "cpu", "--offline-bundle", tmp_path / "bundle")
    assert_usage(prefetch, "--offline-bundle needs an enabled [sources] table with prefetch = true")
    no_easy = _offline_site(tmp_path / "easy", easyconfigs=False)
    easy = plan_run(no_easy, listing, "cpu", "--offline-bundle", tmp_path / "bundle")
    assert_usage(easy, "--offline-bundle needs sources.easyconfigs or shards.easyconfigs")
    no_sources = _offline_site(tmp_path / "sources", source_paths=False)
    sources = plan_run(no_sources, listing, "cpu", "--offline-bundle", tmp_path / "bundle")
    assert_usage(sources, "--offline-bundle needs filesystems.source_paths")
    no_wrapper = _offline_site(tmp_path / "wrap")
    wrapped = plan_run(
        no_wrapper,
        listing,
        "cpu",
        "--offline-bundle",
        tmp_path / "bundle",
        "--require-offline",
    )
    assert_usage(wrapped, "--require-offline needs sources.offline_wrapper")
    ready_root = tmp_path / "ready"
    ready = _offline_site(ready_root, wrapper=True)
    ready_list = ready_root / "build.list"
    ready_list.write_text("Foo-1.0.eb\n")
    plain = plan_ok(ready, ready_list, "cpu")
    assert "offline-order" not in [item["name"] for item in phase(plain, "sources")["commands"]]
    bundle = ready_root / "bundle"
    bundled = plan_ok(ready, ready_list, "cpu", "--offline-bundle", bundle)
    order = command_named(bundled, "sources", "offline-order")
    order_argv = argv_of(order)
    assert "stack" in order_argv and "order" in order_argv
    assert str(bundle / "planner" / "build-order.txt") in order_argv
    assert str(bundle / "planner" / "easystack.yml") in order_argv
    files = command_named(bundled, "sources", "offline-files")
    assert "files" in argv_of(files)
    inspect = next(
        command
        for command in phase(bundled, "sources")["commands"]
        if "inspect" in argv_of(command)
    )
    assert "package" in argv_of(inspect)
    assert str(ready_root / "pyproject.toml") in argv_of(inspect)
    probe = command_named(bundled, "preflight", "probe:eb_stack")
    assert argv_of(probe) == ["eb-stack", "--version"]
    assert argv_of(phase(bundled, "build")["commands"][0])[0] == "eb"
    required = plan_ok(
        ready,
        ready_list,
        "cpu",
        "--offline-bundle",
        bundle,
        "--require-offline",
    )
    assert argv_of(phase(required, "build")["commands"][0])[0] == str(ready_root / "offline")


_SHA_A = "a" * 64
_SHA_B = "b" * 64
_MODULE_ENV = """
[[modules.env]]
module = "OpenMPI/*"
reason = "HPCV-3479: Slurm defaults to pmi2"
[modules.env.set]
SLURM_MPI_TYPE = "pmix"
"""
_ROUTE = """[targets.route]
kind = "command"
command = "/opt/r/route --quiet"
args = ["--root", "{runtime_root}", "--ro", "{shares_ro}", "--rw", "{shares_rw}", "--tag", "{target}-{phase}"]
runtime_root = "/opt/rt"
shares_ro = ["{work_dir}", "/srv/x"]
shares_rw = ["{phase_dir}"]
receipt_digest_env = "DIGEST"
[targets.route.env]
MARK = "{phase_dir}"
"""


def _checked(tmp_path: Path, body: str):
    site = tmp_path / "site.toml"
    site.write_text(body)
    return cli(["check", "--site", site])


def _ebp_plan_id(label: str) -> str:
    return "ebp-" + hashlib.sha256(f"<run-id>-{label}".encode()).hexdigest()[:16]


def test_cpu_prerequisites_without_cpu_args_launch_with_the_build_args(tmp_path):
    shards = tmp_path / "sp"
    shards.mkdir()
    (shards / "cpu.list").write_text("Pre-1.0.eb\n")
    (shards / "s.list").write_text("Foo-1.0.eb\n")
    (shards / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu.list"},"shards":[{"name":"shard-01","file":"s.list"}]}'
    )
    listing = tmp_path / "l.txt"
    listing.write_text("Pre-1.0.eb\nFoo-1.0.eb\n")
    site = tmp_path / "site.toml"

    def launch(body: str) -> tuple[str, str]:
        site.write_text(body)
        plan = plan_ok(site, listing, "cpu", "--shard-plan", shards)
        commands = phase(plan, "build")["commands"]

        def head(name: str) -> str:
            argv = argv_of(next(item for item in commands if item["name"] == name))
            stop = next(i for i, word in enumerate(argv) if word in {"bash", "eb"})
            return " ".join(argv[:stop])

        return head("build:Pre-1.0"), head("build:Foo-1.0")

    base = MINIMAL + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n[sources]\n'
    pre, foo = launch(base)
    assert "-p big -c 64" in pre, pre
    assert pre == foo
    pre, _foo = launch(base.replace("[phase_defaults]", '[phase_defaults]\ncpu = "-p c"'))
    assert pre.endswith("-p c"), pre


def test_cache_finalize_runs_the_argv_through_the_exec_step(tmp_path):
    body = (
        f"{MINIMAL}\n[caches]\n"
        'finalize = ["${EBROOTPYTHON}/bin/python3", "-I", "f.py"]\n'
        'bindings = "/opt/b.json"\n'
        f'bindings_sha256 = "{_SHA_B}"\n'
        'init_module = "2026"\n'
        'modules = ["Py/3", "X/1"]\n'
        "[[caches.targets]]\n"
        'target = "cpu"\n'
        'config = "/opt/c"\n'
        f'config_sha256 = "{_SHA_A}"\n'
        'keep_env = ["PREFIX", "OTHER"]\n'
    )
    site, listing = materialize(tmp_path, body, "Foo-1.0.eb\n")
    plan = plan_ok(site, listing, "cpu")
    command = phase(plan, "caches")["commands"][0]
    argv = argv_of(command)
    index = argv.index("cache-finalize")
    assert argv[index - 1] == "exec"
    assert argv[index + 1 :] == ["--", "${EBROOTPYTHON}/bin/python3", "-I", "f.py"]
    env = command["env"]
    assert env["EB_PIPELINE_CACHE_CONFIG_SHA256"] == _SHA_A
    assert env["EB_PIPELINE_CACHE_BINDINGS_SHA256"] == _SHA_B
    assert env["EB_PIPELINE_CACHE_MODULES"] == "Py/3 X/1"
    assert env["EB_PIPELINE_CACHE_KEEP_ENV"] == "PREFIX OTHER"
    assert env["EB_PIPELINE_CACHE_INIT_MODULE"] == "2026"


def test_cache_finalize_needs_its_pins_and_an_explicit_program(tmp_path):
    good = (
        f"{MINIMAL}\n[caches]\n"
        'finalize = ["/usr/bin/python3"]\n'
        'bindings = "/opt/b"\n'
        f'bindings_sha256 = "{_SHA_B}"\n'
        'init_module = "m"\n'
        "[[caches.targets]]\n"
        'target = "cpu"\n'
        'config = "/opt/c"\n'
        f'config_sha256 = "{_SHA_A}"\n'
    )
    assert _checked(tmp_path, good).returncode == 0
    cases = (
        (good.replace(f'config_sha256 = "{_SHA_A}"\n', ""), "config_sha256 is required"),
        (good.replace(_SHA_A, "AB"), "config_sha256 is not 64"),
        (good.replace(f'bindings_sha256 = "{_SHA_B}"\n', ""), "bindings_sha256: required"),
        (good.replace("/usr/bin/python3", "python3"), "not an absolute path"),
        (good.replace('init_module = "m"\n', ""), "no init_module"),
        (good.replace("[caches]\n", '[caches]\ncommand = "/opt/w"\n'), "not both"),
        (
            good.replace(
                f'config_sha256 = "{_SHA_A}"\n',
                f'config_sha256 = "{_SHA_A}"\nkeep_env = ["A-B"]\n',
            ),
            "not a variable name",
        ),
    )
    for body, want in cases:
        result = _checked(tmp_path, body)
        assert result.returncode == 2, want
        assert want in result.stderr, f"{want}: {result.stderr}"


def test_plan_gives_each_staged_line_its_own_run_id(tmp_path):
    modules = tmp_path / "all" / "Foo"
    modules.mkdir(parents=True)
    (modules / "1.0.lua").write_text("")
    site, listing = materialize(
        tmp_path,
        with_target(f'modules_root = "{tmp_path}"') + "\n[rebuild]\nstaged = true\n",
        "Foo-1.0.eb --rebuild\nFoo-1.0.eb -f\n",
    )
    plan = plan_ok(site, listing, "other")
    ids = []
    for command in phase(plan, "build")["commands"]:
        argv = argv_of(command)
        ids.append(argv[argv.index("--run-id") + 1])
    assert ids == [_ebp_plan_id("Foo-1.0"), _ebp_plan_id("Foo-1.0.2")]
    assert all(len(item) == 20 for item in ids)


def test_with_gids_eb_pipeline_prepares_a_staged_line_itself(tmp_path):
    for module in ("VASP6/6.5.1-foss-2025a", "Foo/1.0"):
        path = tmp_path / "all" / f"{module}.lua"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("")
    licences = (
        "[licences]\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.gids]\nvasp6 = 4242\n"
    )
    target = with_target(f'modules_root = "{tmp_path}"')
    site, listing = materialize(
        tmp_path,
        f"{target}\n[rebuild]\nstaged = true\n{licences}",
        "VASP6-6.5.1-foss-2025a.eb --rebuild\nFoo-1.0.eb --rebuild\n",
    )
    plan = plan_ok(site, listing, "other")
    builds = [
        argv_of(command)
        for command in phase(plan, "build")["commands"]
        if "--prepare" in argv_of(command)
    ]
    assert len(builds) == 2, builds

    def prepare_of(index: int) -> list[str]:
        argv = builds[index]
        at = argv.index("--prepare")
        end = at + argv[at:].index("--")
        return argv[at + 1 : end]

    licensed = prepare_of(0)
    assert licensed[0].endswith("eb-pipeline"), licensed
    assert licensed[1:] == [
        "--prepare-arg=exec",
        "--prepare-arg=staged-prepare",
        "--prepare-arg=--gid=4242",
    ]
    assert prepare_of(1)[1:] == ["--prepare-arg=exec", "--prepare-arg=staged-prepare"]
    site.write_text(
        f'{target}\n[rebuild]\nstaged = true\nprepare = "/site/prepare"\n{licences}'
    )
    own = plan_ok(site, listing, "other")
    argv = argv_of(phase(own, "build")["commands"][0])
    at = argv.index("--prepare")
    assert argv[at + 1] == "/site/prepare"
    assert not any(word.startswith("--prepare-arg") for word in argv)


def test_the_removed_module_shell_keys_are_refused(tmp_path):
    def body(key: str) -> str:
        return MINIMAL.replace("init = []", f'init = []\n{key} = "bash"')

    shell = _checked(tmp_path, body("shell"))
    assert shell.returncode == 2, shell.stderr
    assert (
        "modules.shell: removed in 0.11.0; eb-pipeline runs no shell around a step, "
        "and loads modules through Lmod's JSON interface: drop the key, and set "
        "modules.lmod_cmd if a job has no LMOD_CMD"
    ) in shell.stderr
    init = _checked(tmp_path, body("shell_init"))
    assert init.returncode == 2, init.stderr
    assert any(
        line.startswith("ERROR [check] t: modules.shell_init: removed in 0.11.0")
        for line in init.stderr.splitlines()
    ), init.stderr
    assert (
        "modules.shell_init: removed in 0.11.0; nothing sources a file before a step: "
        "set modules.lmod_cmd if a job has no LMOD_CMD, and build_wrappers for a command "
        "that wraps one line's build"
    ) in init.stderr
    assert _checked(tmp_path, body("lmod_cmd")).returncode == 0


def test_a_forced_line_gets_f_in_a_copy_the_shard_phase_reads(tmp_path):
    site, listing = materialize(tmp_path, MINIMAL, "Foo-1.0.eb\nBar-1.0.eb --rebuild\n")
    forced = plan_run(
        site, listing, "other", "--build-type", "bt", "--force", "Bar-1.0.eb"
    )
    assert forced.returncode == 0, forced.stderr
    assert "forced: Bar-1.0.eb --rebuild -f" in forced.stderr
    assert "Bar-1.0.eb" in forced.stdout
    bad = plan_run(site, listing, "other", "--build-type", "bt", "--force", "Bar;rm.eb")
    assert bad.returncode == 78


def test_environment_names_variables_once_and_in_one_list(tmp_path):
    ok = _checked(
        tmp_path,
        MINIMAL + '\n[environment]\nrefuse = ["LD_PRELOAD"]\ndrop = ["PYTHONPATH"]\n',
    )
    assert ok.returncode == 0, ok.stderr
    bad_name = _checked(tmp_path, MINIMAL + '\n[environment]\nrefuse = ["LD-PRELOAD"]\n')
    assert "environment.refuse: `LD-PRELOAD` is not a variable name" in bad_name.stderr
    both = _checked(tmp_path, MINIMAL + '\n[environment]\nrefuse = ["A"]\ndrop = ["A"]\n')
    assert "environment.drop: `A` is in environment.refuse too" in both.stderr


def test_a_slurm_launch_names_its_program_by_path(tmp_path):
    missing = _checked(tmp_path, MINIMAL.replace('launch = "/opt/slurm/bin/srun"\n', ""))
    assert 'scheduler.launch: required with kind = "slurm"' in missing.stderr
    relative = _checked(
        tmp_path,
        MINIMAL.replace(
            'launch = "/opt/slurm/bin/srun"\n', 'launch = "srun --overlap"\n'
        ),
    )
    assert (
        "scheduler.launch: `srun` is not an absolute path; no program is looked up on PATH"
        in relative.stderr
    )
    absolute = _checked(
        tmp_path,
        MINIMAL.replace(
            'launch = "/opt/slurm/bin/srun"\n', 'launch = "/usr/bin/srun --overlap"\n'
        ),
    )
    assert absolute.returncode == 0, absolute.stderr
    local = MINIMAL.replace('kind = "slurm"', 'kind = "local"').replace(
        'launch = "/opt/slurm/bin/srun"\n', ""
    )
    result = _checked(tmp_path, local)
    assert result.returncode == 0, result.stderr
    assert "scheduler.launch" not in result.stderr


def test_easyconfigs_url_needs_a_repository(tmp_path):
    def errs(extra: str):
        return _checked(tmp_path, f"{MINIMAL}\n[shards]\nenabled = false\n{extra}")

    url = errs('easyconfigs_url = "https://m/ec.git"\n')
    assert "shards.easyconfigs_url: needs easyconfigs_repo" in url.stderr
    git = errs(
        'easyconfigs_url = "https://m/ec.git"\n'
        'easyconfigs_repo = "/c/ec.git"\n'
        "planning_robot_paths = true\n"
    )
    assert "shards.easyconfigs_url: needs shards.git, the absolute path of git" in git.stderr
    bare = errs(
        'easyconfigs_url = "https://m/ec.git"\n'
        'easyconfigs_repo = "/c/ec.git"\n'
        "planning_robot_paths = true\n"
        'git = "git"\n'
    )
    assert "shards.git: not an absolute path; no program is looked up on PATH" in bare.stderr
    fallback = errs('easyconfigs_fallback_urls = ["https://u/ec.git"]\n')
    assert (
        "shards.easyconfigs_fallback_urls: has no effect without easyconfigs_url"
        in fallback.stderr
    )


def test_an_abi_probe_is_a_program_not_a_shell_line(tmp_path):
    def body(probe: str) -> str:
        return (
            f"{MINIMAL}\n[watch.abi_drift]\nenabled = true\n"
            f"[watch.abi_drift.probe]\nglibc = {probe}\n"
            '[watch.abi_drift.providers]\nglibc = ["glibc-2.39.eb"]\n'
        )

    assert _checked(tmp_path, body('["ldd", "--version"]')).returncode == 0
    text = _checked(tmp_path, body('"ldd --version | head -1"'))
    assert (
        "watch.abi_drift.probe.glibc: a string, a shell command line, was removed in 0.11.0"
        in text.stderr
    )
    empty = _checked(tmp_path, body("[]"))
    assert "watch.abi_drift.probe.glibc: command must not be empty" in empty.stderr


def test_a_build_wrapper_runs_one_line_and_not_the_others(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL + '\n[build_wrappers]\n"Foo-1.0.eb" = ["bash", "wrap.sh"]\n',
        "Foo-1.0.eb\nBar-1.0.eb\n",
    )
    assert cli(["check", "--site", site]).returncode == 0
    plan = plan_ok(site, listing, "other")
    commands = phase(plan, "build")["commands"]
    foo = argv_of(commands[0])
    at = foo.index("bash")
    assert foo[at : at + 4] == ["bash", "wrap.sh", "eb", "Foo-1.0.eb"], foo
    assert "wrap.sh" not in argv_of(commands[1])
    bad = _checked(tmp_path, MINIMAL + '\n[build_wrappers]\n"sub/Foo.eb" = []\n')
    assert "is not an easyconfig file name" in bad.stderr
    assert "names no command" in bad.stderr


def test_a_force_left_in_the_list_is_refused_but_run_force_is_not(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL
        + '\n[list]\nallowed_options = ["--rebuild", "-f"]\nrefuse_written = ["-f"]\n',
        "Foo-1.0.eb -f\n",
    )
    written = plan_run(site, listing, "other")
    assert written.returncode == 78, written.stderr
    assert "build list line `Foo-1.0.eb -f`: `-f` is written in the list" in written.stderr
    listing.write_text("Foo-1.0.eb\n")
    forced = plan_run(site, listing, "other", "--force", "Foo-1.0.eb")
    assert forced.returncode == 0, forced.stderr


def test_a_build_wrapper_on_a_staged_rebuild_is_refused(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL
        + "\n[rebuild]\nstaged = true\n"
        + '[build_wrappers]\n"Foo-1.0.eb" = ["bash", "wrap.sh"]\n',
        "Foo-1.0.eb --rebuild\n",
    )
    result = plan_run(site, listing, "other")
    assert result.returncode != 0, result.stderr
    assert "build_wrappers names a wrapper for a line that is a staged rebuild" in result.stderr


def test_eessi_site_install_refuses_split_install_vars(tmp_path):
    site = (
        f"{MINIMAL}\n[modules.eessi]\nsite_install = true\n[rebuild]\nstaged = true\n"
    )
    ok = _checked(tmp_path, site)
    assert ok.returncode == 0, ok.stderr
    assert "software_root" not in ok.stderr
    assert "export_install_vars" not in ok.stderr
    split = site.replace(
        'install_root = "/opt/eb"',
        'install_root = "/opt/eb"\nexport_install_vars = "split"',
    )
    refused = _checked(tmp_path, split)
    assert refused.returncode == 2, refused.stderr
    assert "use `single`" in refused.stderr
    assert "filesystems.export_install_vars: `split`" in refused.stderr
    off = _checked(tmp_path, split.replace("site_install = true", "site_install = false"))
    assert off.returncode == 0, off.stderr


def test_plan_leaves_a_rebuild_line_to_the_build_node(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL + "\n[rebuild]\nstaged = true\n",
        "Foo-1.0.eb --rebuild\nBar-1.0.eb\n",
    )
    plan = plan_ok(site, listing, "other")
    commands = phase(plan, "build")["commands"]
    argv = argv_of(commands[0])
    at = next(i for i in range(len(argv) - 1) if argv[i : i + 2] == ["exec", "rebuild"])
    assert argv[at + 2] == "--module"
    assert argv[at + 3] == "/opt/eb/modules/all/Foo/1.0"
    assert argv[at + 4] == "--mode-file"
    assert argv[at + 5].endswith("/Foo-1.0.rebuild-mode"), argv
    assert argv.count("eb") == 1
    assert commands[0]["note"].startswith(
        "a staged rebuild when the build node has the module file"
    )
    assert "note" not in commands[1]


def test_with_gids_eb_pipeline_plans_its_own_licence_step(tmp_path):
    site, listing = materialize(
        tmp_path,
        MINIMAL
        + "\n[licences]\n"
        'exempt = ["ANSYS"]\n'
        "[licences.groups]\nVASP6 = \"vasp6\"\n"
        "[licences.gids]\nvasp6 = 4242\n"
        "[licences.below_version]\nVASP6 = \"6.6.0\"\n"
        "[licences.required]\n"
        'software = ["VASP6", "ANSYS"]\n',
        "VASP6-6.5.1-foss-2025a.eb --installpath-software=/x\nFoo-1.0-foss-2025a.eb\n",
    )
    plan = plan_ok(site, listing, "other")
    commands = phase(plan, "build")["commands"]
    assert commands[1]["name"] == "licence-apply:VASP6-6.5.1-foss-2025a"
    argv = argv_of(commands[1])
    at = argv.index("licence-apply")
    assert argv[at - 1] == "exec"
    for want in (
        "--easyconfig=VASP6-6.5.1-foss-2025a.eb",
        "--robot-paths-from-eb",
        "--status=<line-status>",
        "--line-option=--installpath-software=/x",
        "--stem=VASP6-6.5.1-foss-2025a",
        "--licensed=ANSYS",
        "--licensed=VASP6",
        "--group=VASP6=vasp6:4242",
        "--below=VASP6=6.6.0",
    ):
        assert want in argv, f"{want} not in {argv}"
    assert len(commands) == 3
    missing = _checked(
        tmp_path,
        MINIMAL + '\n[licences]\n[licences.groups]\nVASP6 = "vasp6"\n[licences.gids]\nother = 1\n',
    )
    assert "licences.gids: no id for group `vasp6` of `VASP6`" in missing.stderr
    both = _checked(
        tmp_path,
        MINIMAL
        + '\n[licences]\napply = "/x"\n[licences.groups]\nVASP6 = "vasp6"\n'
        + "[licences.gids]\nvasp6 = 1\n",
    )
    assert "licences.gids: set gids or apply, not both" in both.stderr


def test_admission_runs_no_shell_command_line(tmp_path):
    text = template_path("eessi-site").read_text(encoding="utf-8")
    cases = (
        (
            'quota_gpfs = "scratch1"\n',
            'quota_cmd = "/opt/q"\n',
            "admission.quota_cmd: removed in 0.11.0",
        ),
        (
            'live_jobs_user = "build-user"\n',
            'live_jobs_user = "build-user"\nlive_jobs_cmd = "squeue"\n',
            "admission.live_jobs_cmd: removed in 0.11.0",
        ),
        (
            'quota_gpfs = "scratch1"\n',
            'quota_gpfs = "scratch1"\nquota_json = "/q.json"\n',
            "two quota sources",
        ),
        ('quota_user = "build-user"\n', "", "admission.quota_user"),
        (
            'live_jobs_user = "build-user"\n',
            'live_jobs_skip = ["probe_"]\n',
            "only read with live_jobs_user",
        ),
        (
            'mmlsquota = "/opt/storage-scale/bin/mmlsquota"\n',
            "",
            "admission.mmlsquota",
        ),
        (
            'mmlsquota = "/opt/storage-scale/bin/mmlsquota"\n',
            'mmlsquota = "mmlsquota"\n',
            "no program is looked up on PATH",
        ),
        ('squeue = "/opt/slurm/bin/squeue"\n', "", "needs scheduler.squeue"),
    )
    path = tmp_path / "site.toml"
    for source, dest, want in cases:
        body = text.replace(source, dest, 1)
        assert body != text, source
        path.write_text(body)
        result = cli(["check", "--site", path])
        assert result.returncode == 2, f"{want}: {result.stderr}"
        assert want in result.stderr, f"{want}: {result.stderr}"


def test_admit_reads_the_gpfs_quota_and_the_live_jobs_as_programs(tmp_path):
    text = template_path("eessi-site").read_text(encoding="utf-8").replace(
        'live_jobs_user = "build-user"\n',
        'live_jobs_user = "build-user"\nlive_jobs_skip = ["probe_", "check-"]\n',
        1,
    )
    site = tmp_path / "site.toml"
    site.write_text(text)
    explained = cli(["explain", "--site", site])
    assert explained.returncode == 0, explained.stderr
    listing = tmp_path / "l.txt"
    listing.write_text("Foo-1.0.eb\n")
    target = cli(["targets", "--site", site]).stdout.splitlines()[0]
    planned = plan_run(site, listing, target)
    assert planned.returncode == 0, planned.stderr
    out = planned.stdout + planned.stderr
    for want in (
        "--quota-gpfs",
        "scratch1",
        "--quota-user",
        "--live-jobs-user",
        "--live-jobs-skip",
        "probe_",
        "check-",
        "--squeue",
        "/opt/slurm/bin/squeue",
        "--mmlsquota",
        "/opt/storage-scale/bin/mmlsquota",
    ):
        assert want in out, want
    assert "--quota-cmd" not in out
    assert "--live-jobs-cmd" not in out


def test_module_env_reaches_the_cache_step_as_json(tmp_path):
    body = (
        f"{MINIMAL}\n[caches]\n"
        'finalize = ["/usr/bin/python3"]\n'
        'init_module = "m"\n'
        "[[caches.targets]]\n"
        'target = "cpu"\n'
        'config = "/opt/c"\n'
        f'config_sha256 = "{_SHA_A}"\n'
        f"{_MODULE_ENV}"
    )
    site, listing = materialize(tmp_path, body, "Foo-1.0.eb\n")
    plan = plan_ok(site, listing, "cpu")
    raw = phase(plan, "caches")["commands"][0]["env"]["EB_PIPELINE_CACHE_MODULE_ENV"]
    table = json.loads(raw)
    assert table[0]["module"] == "OpenMPI/*"
    assert table[0]["set"]["SLURM_MPI_TYPE"] == "pmix"
    assert table[0]["provider"] is None
    site.write_text(body.replace(_MODULE_ENV, ""))
    bare = plan_ok(site, listing, "cpu")
    assert "EB_PIPELINE_CACHE_MODULE_ENV" not in phase(bare, "caches")["commands"][0]["env"]


def test_module_env_entries_are_checked(tmp_path):
    good = f"{MINIMAL}{_MODULE_ENV}"
    assert _checked(tmp_path, good).returncode == 0
    cases = (
        ('module = "OpenMPI/*"', 'module = "OpenMPI"', "is not a `Name/version` glob"),
        ('module = "OpenMPI/*"', 'module = "Open MPI/*"', "is not a `Name/version` glob"),
        (
            'reason = "HPCV-3479: Slurm defaults to pmi2"',
            'reason = " "',
            "give one line",
        ),
        ('SLURM_MPI_TYPE = "pmix"', 'SLURM_MPI_TYPE = "pm\\"ix"', "has a quote"),
        ('SLURM_MPI_TYPE = "pmix"', 'SLURM_MPI_TYPE = "pm\\\\ix"', "a backslash"),
        ('SLURM_MPI_TYPE = "pmix"', 'SLURM_MPI_TYPE = "pm\\nix"', "control character"),
        ('SLURM_MPI_TYPE = "pmix"', '9BAD = "pmix"', "is not an environment variable name"),
        ('SLURM_MPI_TYPE = "pmix"\n', "", "names no variable"),
    )
    for source, dest, want in cases:
        bad = good.replace(source, dest)
        assert bad != good, want
        result = _checked(tmp_path, bad)
        assert want in result.stderr, f"{want}: {result.stderr}"
    provider = _checked(
        tmp_path,
        good.replace('module = "OpenMPI/*"', 'module = "OpenMPI/*"\nprovider = "no key"'),
    )
    assert "is not a provider key" in provider.stderr


def test_read_units_rejects_malformed_prelude_waves(tmp_path):
    shards = tmp_path / "sp"
    shards.mkdir()
    (shards / "cpu-prerequisites.list").write_text(
        "Alpha-1.0.eb\nBeta-1.0.eb\nGamma-1.0.eb\nDelta-1.0.eb\n"
    )
    listing = tmp_path / "l.txt"
    listing.write_text("App-1.0.eb\n")
    site, _listing = materialize(
        tmp_path, MINIMAL + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n', "App-1.0.eb\n"
    )
    (shards / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu-prerequisites.list",'
        '"waves":[{"index":0,"line_indices":[0,0]}]},"shards":[]}'
    )
    duplicate = plan_run(site, listing, "other", "--shard-plan", shards)
    assert duplicate.returncode != 0, duplicate.stderr
    assert "duplicate line index" in duplicate.stderr
    (shards / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu-prerequisites.list",'
        '"waves":[{"index":0,"line_indices":[0,1]}]},"shards":[]}'
    )
    short = plan_run(site, listing, "other", "--shard-plan", shards)
    assert "covers 2 of 4" in short.stderr


def test_plan_groups_prelude_waves_by_prelude_batching(tmp_path):
    shards = tmp_path / "sp"
    shards.mkdir()
    (shards / "cpu-prerequisites.list").write_text(
        "Alpha-1.0.eb\nBeta-1.0.eb\nGamma-1.0.eb\nDelta-1.0.eb\n"
    )
    (shards / "shard-01.list").write_text("App1-1.0.eb\nApp2-1.0.eb\n")
    (shards / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu-prerequisites.list","waves":['
        '{"index":0,"line_indices":[0,1,2],"modules":["Alpha/1.0","Beta/1.0","Gamma/1.0"]},'
        '{"index":1,"line_indices":[3],"modules":["Delta/1.0"]}]},'
        '"shards":[{"name":"shard-01","file":"shard-01.list"}]}'
    )
    listing = tmp_path / "l.txt"
    listing.write_text("App1-1.0.eb\nApp2-1.0.eb\n")
    site = tmp_path / "site.toml"

    def names(extra: str) -> list[str]:
        body = with_target("") + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n[sources]\n'
        if extra:
            body = body.replace("[shards]", f"[shards]\n{extra}")
        site.write_text(body)
        plan = plan_ok(site, listing, "other", "--shard-plan", shards)
        return [command["name"] for command in phase(plan, "build")["commands"]]

    assert names("") == [
        "build-batch:cpu-prerequisites:0",
        "build:Delta-1.0",
        "build:App1-1.0",
        "build:App2-1.0",
    ]
    site.write_text(
        with_target("")
        + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n'
        + 'prelude_batching = "unit"\nprelude_concurrency = 2\n[sources]\n'
    )
    unit = plan_ok(site, listing, "other", "--shard-plan", shards)
    unit_commands = phase(unit, "build")["commands"]
    assert [command["name"] for command in unit_commands] == [
        "build-batch:cpu-prerequisites:0",
        "build:App1-1.0",
        "build:App2-1.0",
    ]
    batch = argv_of(unit_commands[0])
    assert "run-batch" in batch and "--spec" in batch
    assert "2 wave(s) (concurrency 2)" in unit_commands[0]["note"]
    assert names('prelude_batching = "waves"\nprelude_max_batch = 2') == [
        "build-batch:cpu-prerequisites:0",
        "build:Gamma-1.0",
        "build:Delta-1.0",
        "build:App1-1.0",
        "build:App2-1.0",
    ]
    assert names('prelude_batching = "line"') == [
        "build:Alpha-1.0",
        "build:Beta-1.0",
        "build:Gamma-1.0",
        "build:Delta-1.0",
        "build:App1-1.0",
        "build:App2-1.0",
    ]
    routed = _ROUTE.replace("[targets.route.env]", 'phases = ["build"]\n[targets.route.env]')
    site.write_text(
        with_target(routed) + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n[sources]\n'
    )
    routed_plan = plan_ok(site, listing, "other", "--shard-plan", shards)
    routed_argv = argv_of(phase(routed_plan, "build")["commands"][0])
    at = routed_argv.index("run-batch")
    assert "/opt/r/route" in routed_argv[:at], routed_argv


# --- template lint ---


def test_templates_hold_placeholders_and_pass_check():
    paths = sorted(TEMPLATE_DIR.glob("*.toml"))
    assert len(paths) >= 2
    deny = deny_from_env()
    for path in paths:
        text = path.read_text(encoding="utf-8")
        assert lint_hits(text, []) == [], path.name
        assert lint_hits(text, deny) == [], path.name
        result = cli(["check", "--site", path])
        assert result.returncode == 0, result.stderr


def test_lint_catches_site_values_deny_text_and_invalid_toml(monkeypatch):
    good = """\
a = "/opt/eb/sources"
b = ["/scratch/x:/srv/y"]
c = "<scratch>/tmp"
d = "-p batch -N 1 -t 15:00"
e = "https://example.org/x"
f = "user@node.example.org"
g = "foss/2026.1 GCC:-march=x86-64-v3 Foo-1.0-foss-2025a.eb"
h = "https://user:password@hooks.example.org/x"
"""
    assert lint_hits(good) == []
    bad = """\
a = "/home/builder/eb"
b = "login.cluster.net"
c = "https://git.corp.example.com/x"
d = "-o /projects/lab/x"
"""
    hits = lint_hits(bad)
    assert len(hits) == 4
    assert any(item.startswith("a: path `/home/builder/eb`") for item in hits)
    assert any("login.cluster.net" in item and item.startswith("b: host `") for item in hits)
    assert any("git.corp.example.com" in item for item in hits)
    assert any("/projects/lab/x" in item for item in hits)
    assert lint_hits('p = "/home/someone/eb"')
    assert lint_hits('h = "login.cluster.net"')
    monkeypatch.setenv("EB_PIPELINE_LINT_DENY", " secret-site , , lab-name ")
    assert deny_from_env() == ["secret-site", "lab-name"]
    denied = lint_hits('name = "secret-site"\n', deny_from_env())
    assert denied == ["name: value contains the denied text `secret-site`"]
    assert lint_hits("a = [")[0].startswith("not valid TOML:")
    for path in TEMPLATE_DIR.glob("*.toml"):
        assert lint_hits(path.read_text(encoding="utf-8"), ["secret-site"]) == []


def test_help_lists_plan_surface_and_exit_codes():
    result = cli(["--help"])
    assert result.returncode == 0, result.stderr
    help_text = result.stdout
    flat = " ".join(help_text.split())
    carried = flat.split("Output streams: stdout carries ", 1)[1].split(" output only.", 1)[0]
    for name in ("plan", "explain", "schema", "init", "targets", "run --dry-run", "watch --dry-run"):
        assert name in carried, name
    assert "eb-stack stack admit" in help_text
    assert "eb-stack stack shard" in help_text
    assert "eb-stack admit    " not in help_text
    assert "eb-stack shard    " not in help_text
    lines = help_text.splitlines()
    start = lines.index("Exit codes:") + 1
    codes = []
    for line in lines[start:]:
        if not line.strip():
            break
        token = line.split(None, 1)[0]
        if token.isdigit():
            codes.append(int(token))
    assert codes == [0, 1, 2, 75, 78, 130, 143]


def test_help_and_version_report_stdout_write_failures():
    for option in ("--help", "--version"):
        with open("/dev/full", "wb") as full:
            result = subprocess.run(
                [bin_path("eb-pipeline"), option],
                stdout=full,
                stderr=subprocess.PIPE,
                stdin=subprocess.DEVNULL,
                env=clean_env(strip_pipeline_vars=True),
                check=False,
            )
        assert result.returncode == 1, option
        err = result.stderr.decode()
        assert err.count("\n") == 1, err
        assert "ERROR [main] -: cannot write stdout:" in err

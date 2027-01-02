"""EB_STACK_FILL_REAL-gated test: `eb-pipeline run-fill` against an unmodified
`eb-stack` that has `stack fill`."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from helpers import run_bin, write_exec
from test_real_eb_stack import check_sharded_run_and_resume

pytestmark = pytest.mark.skipif(
    not os.environ.get("EB_STACK_FILL_REAL"),
    reason="EB_STACK_FILL_REAL names no eb-stack binary",
)

EB_STUB = """#!/bin/sh
echo "$1 par=${EASYBUILD_PARALLEL:-unset}" >> "${CALLS:?}"
exit 0
"""

RECIPES = (
    ("Foo", "1.0", ""),
    ("Bar", "2.0", "dependencies = [('Foo', '1.0')]\n"),
    ("Baz", "3.0", ""),
)


def test_automatic_pull_admits_one_node_and_resumes_without_rebuilding(tmp_path: Path) -> None:
    stack = Path(os.environ["EB_STACK_FILL_REAL"]).resolve()
    check_sharded_run_and_resume(tmp_path, stack, static=False)


def test_run_fill_drains_a_plan_that_stack_shard_wrote(tmp_path: Path) -> None:
    eb_stack = Path(os.environ["EB_STACK_FILL_REAL"]).resolve()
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
    # Bar is listed before Foo, which it needs.
    build_list = tmp_path / "list.txt"
    build_list.write_text(f"{lines[1]}\n{lines[0]}\n{lines[2]}\n", encoding="utf-8")
    plan_dir = tmp_path / "plan"
    shard = subprocess.run(
        [
            os.fspath(eb_stack),
            "stack",
            "shard",
            "--build-list",
            os.fspath(build_list),
            "--shards",
            "2",
            "--easyconfigs",
            os.fspath(tmp_path / "easyconfigs"),
            "--out-dir",
            os.fspath(plan_dir),
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert shard.returncode == 0, shard.stderr
    tasks = json.loads((plan_dir / "schedule.json").read_text(encoding="utf-8"))["tasks"]
    assert len(tasks) >= 3, tasks

    eb = write_exec(tmp_path / "eb", EB_STUB)
    calls = tmp_path / "eb.calls"
    report = tmp_path / "report.json"
    args = [
        "run-fill",
        "--plan-dir", plan_dir,
        "--log-dir", tmp_path / "logs",
        "--report", report,
        "--worker", "node1",
        "--cores", "4",
        "--mem-mb", "32000",
        "--poll", "1",
        "--eb", eb,
        "--eb-stack", eb_stack,
    ]
    res = run_bin("eb-pipeline", args, env={"CALLS": str(calls)}, timeout=120.0)
    assert res.returncode == 0, res.stderr

    built = calls.read_text(encoding="utf-8").splitlines()
    files = [line.split(" par=")[0] for line in built]
    assert sorted(set(files)) == sorted(lines), built
    assert files.index(lines[0]) < files.index(lines[1]), built
    for line in built:
        par = int(line.rsplit("par=", 1)[1])
        assert 1 <= par <= 4, built
    items = json.loads(report.read_text(encoding="utf-8"))["items"]
    assert len(items) == len(tasks), items
    assert all(item["exit_code"] == 0 for item in items), items
    assert (plan_dir / "schedule-state.json").is_file()

    # Every task built, so a second agent starts nothing.
    again = run_bin("eb-pipeline", args, env={"CALLS": str(calls)}, timeout=60.0)
    assert again.returncode == 0, again.stderr
    assert calls.read_text(encoding="utf-8").splitlines() == built


COUNTING_EB = """#!/bin/sh
echo "+1" >> "${CALLS:?}"
sleep 1
echo "-1" >> "$CALLS"
"""


def _independent_recipes(root: Path, eb_stack: Path) -> Path:
    """A plan of three recipes that need nothing from each other."""
    names = [f"{name}-1.0-GCCcore-13.2.0.eb" for name in ("Foo", "Bar", "Baz")]
    for filename in names:
        name = filename.split("-")[0]
        folder = root / "easyconfigs" / name[0].lower() / name
        folder.mkdir(parents=True)
        (folder / filename).write_text(
            "easyblock = 'ConfigureMake'\n"
            f"name = '{name}'\n"
            "version = '1.0'\n"
            "homepage = 'https://example.invalid'\n"
            "description = 'fixture'\n"
            "toolchain = {'name': 'GCCcore', 'version': '13.2.0'}\n",
            encoding="utf-8",
        )
    (root / "list.txt").write_text("\n".join(names) + "\n", encoding="utf-8")
    shard = subprocess.run(
        [eb_stack, "stack", "shard", "--build-list", root / "list.txt", "--shards", "2"]
        + ["--easyconfigs", root / "easyconfigs", "--out-dir", root / "plan"],
        check=False,
        capture_output=True,
        text=True,
    )
    assert shard.returncode == 0, shard.stderr
    return root / "plan"


def test_run_fill_keeps_to_memory_that_slurm_gave_per_cpu(tmp_path: Path) -> None:
    from helpers import memory_limit_mib

    eb_stack = Path(os.environ["EB_STACK_FILL_REAL"]).resolve()
    eb = write_exec(tmp_path / "eb", COUNTING_EB)
    for per_cpu in (1536, 3072, 512):
        # eb-stack sets aside 3072 MB for one of these recipes on one core.
        at_once = min(2 * per_cpu, memory_limit_mib()) // 3072
        case = tmp_path / str(per_cpu)
        case.mkdir()
        plan_dir = _independent_recipes(case, eb_stack)
        calls = case / "calls"
        calls.touch()
        res = run_bin(
            "eb-pipeline",
            ["run-fill", "--plan-dir", plan_dir, "--log-dir", case / "logs"]
            + ["--report", case / "report.json", "--worker", "node1", "--poll", "1"]
            + ["--eb", eb, "--eb-stack", eb_stack],
            env={
                "CALLS": str(calls),
                "SLURM_CPUS_ON_NODE": "2",
                "SLURM_MEM_PER_CPU": str(per_cpu),
                "SLURM_MEM_PER_NODE": None,
            },
            timeout=120.0,
        )
        assert res.returncode == (0 if at_once else 1), res.stderr
        running = most = 0
        for step in calls.read_text(encoding="utf-8").split():
            running += int(step)
            most = max(most, running)
        assert most == at_once, (per_cpu, calls.read_text(encoding="utf-8"))
    assert "no task left can start in this allocation (2 core(s), 1024 MB): L1, L2, L3" in res.stderr

"""Black-box contracts for `eb-pipeline run-fill`, the node agent that builds
what `eb-stack stack fill` hands a node."""

from __future__ import annotations

import json
import sys
from pathlib import Path

from helpers import run_bin, write_exec

# A stand-in for `eb-stack stack fill --json`. It hands out the tasks of
# PLAN (a JSON list of {"id", "cores"}) on its first call, records every
# argv, and answers `complete` once each of them was reported.
FAKE_EB_STACK = f"""#!{sys.executable}
import json, os, sys
state_path = os.environ["FAKE_STATE"]
plan = json.loads(os.environ["FAKE_PLAN"])
try:
    state = json.load(open(state_path))
except FileNotFoundError:
    state = {{"calls": [], "handed": False, "ended": []}}
argv = sys.argv[1:]
state["calls"].append(argv)
for flag in ("--done", "--failed"):
    for i, arg in enumerate(argv):
        if arg == flag:
            state["ended"].append([flag, argv[i + 1]])
answer = {{"done": 0, "failed": 0, "running": 0, "tasks": len(plan)}}
code = 0
if not state["handed"]:
    state["handed"] = True
    answer["status"] = "start"
    answer["start"] = [
        {{"id": t["id"], "cores": t["cores"], "mem_mb": 1, "seconds": 1, "text": "x.eb"}}
        for t in plan
    ]
elif len(state["ended"]) >= len(plan):
    failed = any(flag == "--failed" for flag, _ in state["ended"])
    answer["status"] = "stuck" if failed else "complete"
    code = 77 if failed else 76
else:
    answer["status"] = "wait"
    code = 75
json.dump(state, open(state_path, "w"))
print(json.dumps(answer))
sys.exit(code)
"""

WORKER = (
    "#!/bin/sh\n"
    'echo "par=${EASYBUILD_PARALLEL:-unset} bp=${EASYBUILD_BUILDPATH:-unset}"\n'
    'exit "$1"\n'
)


def _setup(tmp_path: Path, plan: list[dict], codes: dict[str, int]):
    fake = write_exec(tmp_path / "bin" / "eb-stack", FAKE_EB_STACK)
    worker = write_exec(tmp_path / "worker.sh", WORKER)
    bp = tmp_path / "bp"
    bp.mkdir()
    spec = {
        "tasks": [
            {
                "task": t["id"],
                "stem": t["stem"],
                "argv": [str(worker), str(codes.get(t["id"], 0))],
                "log_path": str(tmp_path / "logs" / f"{t['stem']}.log"),
            }
            for t in plan
        ]
    }
    spec_path = tmp_path / "spec.json"
    spec_path.write_text(json.dumps(spec), encoding="utf-8")
    report = tmp_path / "report.json"
    state = tmp_path / "state.json"
    env = {
        "FAKE_STATE": str(state),
        "FAKE_PLAN": json.dumps([{"id": t["id"], "cores": t["cores"]} for t in plan]),
        "EASYBUILD_BUILDPATH": str(bp),
    }
    args = [
        "run-fill",
        "--spec",
        str(spec_path),
        "--report",
        str(report),
        "--plan-dir",
        str(tmp_path / "plan"),
        "--worker",
        "node1",
        "--cores",
        "8",
        "--mem-mb",
        "16000",
        "--lease",
        "30",
        "--poll",
        "1",
        "--eb-stack",
        str(fake),
    ]
    return args, env, report, state, bp


def test_run_fill_builds_each_task_on_the_cores_it_was_given(tmp_path: Path) -> None:
    plan = [
        {"id": "L1", "stem": "Alpha-1.0", "cores": 3},
        {"id": "M:zlib/1.3.1", "stem": "zlib-1.3.1", "cores": 5},
    ]
    args, env, report, state, bp = _setup(tmp_path, plan, {})
    res = run_bin("eb-pipeline", args, env=env, timeout=60.0)
    assert res.returncode == 0, res.stderr

    alpha = (tmp_path / "logs" / "Alpha-1.0.log").read_text(encoding="utf-8")
    zlib = (tmp_path / "logs" / "zlib-1.3.1.log").read_text(encoding="utf-8")
    assert "par=3" in alpha and f"bp={bp}/Alpha-1.0" in alpha, alpha
    assert "par=5" in zlib and f"bp={bp}/zlib-1.3.1" in zlib, zlib

    items = json.loads(report.read_text(encoding="utf-8"))["items"]
    assert sorted(i["stem"] for i in items) == ["Alpha-1.0", "zlib-1.3.1"]
    assert all(i["exit_code"] == 0 for i in items)

    seen = json.loads(state.read_text(encoding="utf-8"))
    first = seen["calls"][0]
    assert first[:3] == ["stack", "fill", "--json"], first
    for flag, value in (("--worker", "node1"), ("--cores", "8"), ("--mem-mb", "16000"), ("--lease", "30")):
        assert first[first.index(flag) + 1] == value, first
    ended = sorted(seen["ended"])
    assert [flag for flag, _ in ended] == ["--done", "--done"], ended
    assert sorted(value.rsplit("=", 1)[0] for _, value in ended) == ["L1", "M:zlib/1.3.1"]


def test_run_fill_reports_a_failed_task_and_exits_with_its_status(tmp_path: Path) -> None:
    plan = [
        {"id": "L1", "stem": "Alpha-1.0", "cores": 4},
        {"id": "L2", "stem": "Beta-1.0", "cores": 4},
    ]
    args, env, report, state, _ = _setup(tmp_path, plan, {"L2": 3})
    res = run_bin("eb-pipeline", args, env=env, timeout=60.0)
    assert res.returncode == 3, res.stderr

    items = {i["stem"]: i["exit_code"] for i in json.loads(report.read_text(encoding="utf-8"))["items"]}
    assert items == {"Alpha-1.0": 0, "Beta-1.0": 3}
    seen = json.loads(state.read_text(encoding="utf-8"))
    assert ["--failed", "L2"] in seen["ended"], seen["ended"]


def test_run_fill_requires_its_arguments(tmp_path: Path) -> None:
    res = run_bin("eb-pipeline", ["run-fill", "--spec", str(tmp_path / "s.json")])
    assert res.returncode == 2
    assert "--report is required" in res.stderr
    res = run_bin(
        "eb-pipeline",
        ["run-fill", "--spec", "s", "--report", "r", "--plan-dir", "p", "--worker", "w", "--cores", "0"],
    )
    assert res.returncode == 2
    assert "--cores is at least 1" in res.stderr


def test_run_fill_builds_from_the_schedule_when_no_spec_is_given(tmp_path: Path) -> None:
    fake = write_exec(tmp_path / "bin" / "eb-stack", FAKE_EB_STACK)
    eb = write_exec(
        tmp_path / "eb.sh",
        '#!/bin/sh\necho "args=$* par=${EASYBUILD_PARALLEL:-unset}"\n',
    )
    plan_dir = tmp_path / "plan"
    plan_dir.mkdir()
    schedule = {
        "tasks": [
            {"id": "M:zlib/1.3.1", "text": "zlib-1.3.1.eb"},
            {"id": "L2", "text": "Alpha-1.0.eb --robot"},
        ]
    }
    (plan_dir / "schedule.json").write_text(json.dumps(schedule), encoding="utf-8")
    report = tmp_path / "report.json"
    logs = tmp_path / "logs"
    env = {
        "FAKE_STATE": str(tmp_path / "state.json"),
        "FAKE_PLAN": json.dumps([{"id": "M:zlib/1.3.1", "cores": 2}, {"id": "L2", "cores": 6}]),
    }
    res = run_bin(
        "eb-pipeline",
        [
            "run-fill",
            "--report", str(report),
            "--plan-dir", str(plan_dir),
            "--log-dir", str(logs),
            "--worker", "node1",
            "--cores", "8",
            "--poll", "1",
            "--eb", str(eb),
            "--eb-stack", str(fake),
        ],
        env=env,
        timeout=60.0,
    )
    assert res.returncode == 0, res.stderr
    zlib = (logs / "M_zlib_1.3.1.log").read_text(encoding="utf-8")
    alpha = (logs / "L2.log").read_text(encoding="utf-8")
    assert "args=zlib-1.3.1.eb par=2" in zlib, zlib
    assert "args=Alpha-1.0.eb --robot par=6" in alpha, alpha
    items = json.loads(report.read_text(encoding="utf-8"))["items"]
    assert sorted(i["stem"] for i in items) == ["L2", "M_zlib_1.3.1"]


def test_run_fill_without_a_spec_needs_a_log_directory(tmp_path: Path) -> None:
    res = run_bin(
        "eb-pipeline",
        ["run-fill", "--report", "r", "--plan-dir", "p", "--worker", "w", "--cores", "4"],
    )
    assert res.returncode == 2
    assert "--spec or --log-dir is required" in res.stderr

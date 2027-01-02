"""Black-box contracts for `eb-pipeline run-fill`, the node agent that builds
what `eb-stack stack fill` hands a node."""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

from helpers import memory_limit_mib, run_bin, write_exec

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


# `eb-stack` for a whole `eb-pipeline run`: it answers `stack fill` from
# $STUB_DIR/fill-plan.json and records every call beside the other stubs.
PULL_EB_STACK = f"""#!{sys.executable}
import json, os, sys
d = os.environ["STUB_DIR"]
argv = sys.argv[1:]
if argv[:1] == ["--version"]:
    print("eb-stack 0.20.0")
    sys.exit(0)
with open(os.path.join(d, "eb-stack.calls"), "a") as log:
    log.write(" ".join(argv[1:]) + "\\n")
if argv[:2] != ["stack", "fill"]:
    sys.exit(0)
plan = json.load(open(os.path.join(d, "fill-plan.json")))
state_path = os.path.join(d, "fill-state.json")
try:
    state = json.load(open(state_path))
except FileNotFoundError:
    state = {{"handed": False, "ended": 0}}
state["ended"] += sum(1 for a in argv if a in ("--done", "--failed"))
answer = {{"done": 0, "failed": 0, "running": 0, "tasks": len(plan)}}
code = 0
if not state["handed"]:
    state["handed"] = True
    answer["status"] = "start"
    answer["start"] = [
        {{"id": t["id"], "cores": t["cores"], "mem_mb": 1, "seconds": 1, "text": "x.eb"}}
        for t in plan
    ]
elif state["ended"] >= len(plan):
    answer["status"] = "complete"
    code = 76
else:
    answer["status"] = "wait"
    code = 75
json.dump(state, open(state_path, "w"))
print(json.dumps(answer))
sys.exit(code)
"""


def _pull_plan(root: Path, tasks: list[dict]) -> Path:
    plan = root / "saved-shards"
    plan.mkdir()
    (plan / "plan.json").write_text(
        '{"prelude":{"file":null},"shards":['
        '{"name":"saved-01","file":"saved-01.list","inode_footprint":111},'
        '{"name":"saved-02","file":"saved-02.list","inode_footprint":222}]}',
        encoding="utf-8",
    )
    (plan / "saved-01.list").write_text("Foo-1.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "saved-02.list").write_text("Bar-2.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "schedule.json").write_text(
        json.dumps({"schema_version": 1, "tasks": tasks}), encoding="utf-8"
    )
    return plan


def test_run_pulls_a_saved_shard_plan_through_the_node_agent(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(
        json.dumps([{"id": "L1", "cores": 3}, {"id": "L2", "cores": 5}]), encoding="utf-8"
    )

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code == 0, out.stderr
    built = sorted(line.split(" ")[0] for line in env.calls("eb.calls"))
    assert built == ["Bar-2.0-foss-2025a.eb", "Foo-1.0-foss-2025a.eb"], built
    fills = [line for line in env.calls("eb-stack.calls") if line.startswith("fill ")]
    assert len(fills) >= 2, fills
    assert f"--plan-dir {plan}" in fills[0] and "--worker " in fills[0], fills[0]
    assert sum(line.count("--done ") for line in fills) == 2, fills
    assert out.result is not None
    assert out.result["sharded"] is True
    assert out.result["counts"]["success"] == 2


def test_run_reports_a_line_another_node_built_as_skipped(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(
        json.dumps([{"id": "L2", "cores": 4}]), encoding="utf-8"
    )

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code == 0, out.stderr
    assert [line.split(" ")[0] for line in env.calls("eb.calls")] == ["Bar-2.0-foss-2025a.eb"]
    assert out.result is not None
    by_file = {line["easyconfig"]: line for line in out.result["lines"] if line["phase"] == "build"}
    assert by_file["Bar-2.0-foss-2025a.eb"]["status"] == "success"
    assert by_file["Foo-1.0-foss-2025a.eb"]["status"] == "skipped"
    assert "another node" in by_file["Foo-1.0-foss-2025a.eb"]["note"]


def test_run_refuses_pull_without_a_shard_plan(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST, extra=["--pull"])
    assert out.code == 2
    assert "--pull needs --shard-plan" in out.stderr


def test_run_refuses_pull_on_a_plan_with_cpu_prerequisites(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = env.root / "saved-shards"
    plan.mkdir()
    (plan / "cpu.list").write_text("Pre-1.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "saved-01.list").write_text("Foo-1.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu.list","inode_footprint":5},"prelude":{"file":null},"shards":['
        '{"name":"saved-01","file":"saved-01.list","inode_footprint":111}]}',
        encoding="utf-8",
    )
    (plan / "schedule.json").write_text(
        json.dumps(
            {
                "schema_version": 1,
                "tasks": [
                    {"id": "M:Pre/1.0", "text": "Pre-1.0-foss-2025a.eb"},
                    {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
                ],
            }
        ),
        encoding="utf-8",
    )
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(json.dumps([{"id": "L1", "cores": 3}]), encoding="utf-8")

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code == 2, out.stderr
    assert "this plan has CPU prerequisites" in out.stderr
    assert env.calls("eb.calls") == []


def test_run_refuses_pull_when_a_line_has_no_schedule_task(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(env.root, [{"id": "L1", "text": "Foo-1.0-foss-2025a.eb"}])
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(json.dumps([{"id": "L1", "cores": 3}]), encoding="utf-8")

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code != 0, out.stderr
    assert "names the line Bar-2.0-foss-2025a.eb" in out.stderr
    assert env.calls("eb.calls") == []


def test_run_fill_takes_cores_and_memory_from_the_allocation(tmp_path: Path) -> None:
    plan = [{"id": "L1", "stem": "Alpha-1.0", "cores": 2}]
    args, env, report, state, _ = _setup(tmp_path, plan, {})
    kept: list[str] = []
    skip = False
    for arg in args:
        if skip:
            skip = False
            continue
        if arg in ("--cores", "--mem-mb"):
            skip = True
            continue
        kept.append(arg)
    env = dict(env, SLURM_CPUS_ON_NODE="7", SLURM_MEM_PER_NODE="4096")
    res = run_bin("eb-pipeline", kept, env=env, timeout=60.0)
    assert res.returncode == 0, res.stderr
    first = json.loads(state.read_text(encoding="utf-8"))["calls"][0]
    assert first[first.index("--cores") + 1] == "7", first
    assert first[first.index("--mem-mb") + 1] == str(min(4096, memory_limit_mib())), first
    items = json.loads(report.read_text(encoding="utf-8"))["items"]
    assert items[0]["stem"] == "Alpha-1.0"


def _drop_flags(args: list[str], names: set[str]) -> list[str]:
    kept: list[str] = []
    skip = False
    for arg in args:
        if skip:
            skip = False
            continue
        if arg in names:
            skip = True
            continue
        kept.append(arg)
    return kept


def _set_flag(args: list[str], name: str, value: str) -> list[str]:
    out: list[str] = []
    skip = False
    for arg in args:
        if skip:
            out.append(value)
            skip = False
            continue
        out.append(arg)
        if arg == name:
            skip = True
    return out


def _fill_call(args: list[str], env: dict[str, str | None]) -> list[str]:
    state = Path(str(env["FAKE_STATE"]))
    res = run_bin("eb-pipeline", args, env=env, timeout=60.0)
    assert res.returncode == 0, res.stderr
    return json.loads(state.read_text(encoding="utf-8"))["calls"][0]


def test_run_fill_keeps_explicit_counts_and_replaces_a_zero_allocation(tmp_path: Path) -> None:
    plan = [{"id": "L1", "stem": "Alpha-1.0", "cores": 2}]
    seen = max(len(os.sched_getaffinity(0)), 1)

    def once(name: str, args_of, extra: dict[str, str | None]) -> list[str]:
        args, env, _, _, _ = _setup(tmp_path / name, plan, {})
        return _fill_call(args_of(args), dict(env, **extra))

    explicit = once(
        "explicit",
        lambda args: _set_flag(_set_flag(args, "--cores", "3"), "--mem-mb", "512"),
        {"SLURM_CPUS_ON_NODE": "7", "SLURM_MEM_PER_NODE": "4096"},
    )
    assert explicit[explicit.index("--cores") + 1] == "3", explicit
    assert explicit[explicit.index("--mem-mb") + 1] == "512", explicit

    zero_mem = once(
        "zero-mem",
        lambda args: _set_flag(args, "--mem-mb", "0"),
        {"SLURM_CPUS_ON_NODE": "7", "SLURM_MEM_PER_NODE": "4096"},
    )
    assert zero_mem[zero_mem.index("--cores") + 1] == "8", zero_mem
    assert zero_mem[zero_mem.index("--mem-mb") + 1] == "0", zero_mem

    absent = once(
        "absent",
        lambda args: _drop_flags(args, {"--cores", "--mem-mb"}),
        {"SLURM_CPUS_ON_NODE": "0", "SLURM_MEM_PER_NODE": "0"},
    )
    assert absent[absent.index("--cores") + 1] == str(seen), absent
    assert absent[absent.index("--mem-mb") + 1] == str(memory_limit_mib()), absent

    unread = once(
        "unread",
        lambda args: _drop_flags(args, {"--cores", "--mem-mb"}),
        {"SLURM_CPUS_ON_NODE": "nope", "SLURM_MEM_PER_NODE": "nope"},
    )
    assert unread[unread.index("--cores") + 1] == str(seen), unread
    assert unread[unread.index("--mem-mb") + 1] == str(memory_limit_mib()), unread


def test_run_fill_counts_memory_that_slurm_gave_per_cpu(tmp_path: Path) -> None:
    plan = [{"id": "L1", "stem": "Alpha-1.0", "cores": 2}]
    args, env, _, _, _ = _setup(tmp_path, plan, {})
    call = _fill_call(
        _drop_flags(_set_flag(args, "--cores", "3"), {"--mem-mb"}),
        dict(env, SLURM_CPUS_ON_NODE="7", SLURM_MEM_PER_CPU="512", SLURM_MEM_PER_NODE=None),
    )
    assert call[call.index("--cores") + 1] == "3", call
    assert call[call.index("--mem-mb") + 1] == str(min(7 * 512, memory_limit_mib())), call


def _stuck_eb_stack(path: Path, failed: int, blocked: list[str], **more: object) -> Path:
    answer = {"status": "stuck", "done": 0, "failed": failed, "running": 0, "tasks": 9, "blocked": blocked, **more}
    return write_exec(path, f"#!/bin/sh\necho '{json.dumps(answer)}'\nexit 77\n")


def test_run_fill_says_why_no_task_can_start(tmp_path: Path) -> None:
    plan = [{"id": "L1", "stem": "Alpha-1.0", "cores": 2}]
    args, env, report, _, _ = _setup(tmp_path, plan, {})
    many = [f"L{n}" for n in range(1, 9)]
    for failed, blocked, expected in (
        (0, ["L1", "L2"], "no task left can start in this allocation (8 core(s), 16000 MB): L1, L2"),
        (0, many, "no task left can start in this allocation (8 core(s), 16000 MB): L1, L2, L3, L4, L5 and 3 more"),
        (1, ["L2"], "no task left can start, 1 failed: L2"),
        (2, [], "no task is left, 2 failed"),
    ):
        fake = _stuck_eb_stack(tmp_path / "stuck" / "eb-stack", failed, blocked)
        res = run_bin("eb-pipeline", _set_flag(args, "--eb-stack", str(fake)), env=env, timeout=60.0)
        assert res.returncode == 1, res.stderr
        assert f"ERROR [fill] node1: {expected}\n" in res.stderr, res.stderr
        assert json.loads(report.read_text(encoding="utf-8")) == {"items": [], "reason": expected}


def test_run_fill_says_which_allocation_would_do(tmp_path: Path) -> None:
    plan = [{"id": "L1", "stem": "Alpha-1.0", "cores": 2}]
    args, env, report, _, _ = _setup(tmp_path, plan, {})
    least = {"id": "L1", "cores": 1, "mem_mb": 20480, "seconds": 60}
    most = {"cores": 4, "mem_mb": 65536, "seconds": 900}
    fake = _stuck_eb_stack(
        tmp_path / "stuck" / "eb-stack", 0, ["L1", "L2"], required={"least": least, "most": most}
    )
    res = run_bin("eb-pipeline", _set_flag(args, "--eb-stack", str(fake)), env=env, timeout=60.0)
    assert res.returncode == 1, res.stderr
    expected = (
        "no task left can start in this allocation (8 core(s), 16000 MB): L1, L2."
        " Enough for L1: 1 core(s), 20480 MB."
        " Enough for all that can build: 4 core(s), 65536 MB"
    )
    assert f"ERROR [fill] node1: {expected}\n" in res.stderr, res.stderr
    assert json.loads(report.read_text(encoding="utf-8")) == {"items": [], "reason": expected}


def test_run_names_why_the_node_agent_built_nothing(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    stuck = {"status": "stuck", "done": 0, "failed": 0, "running": 0, "tasks": 2, "blocked": ["L1", "L2"]}
    handing_out = "if not state[\"handed\"]:"
    assert PULL_EB_STACK.count(handing_out) == 1
    write_exec(
        env.stubs / "eb-stack",
        PULL_EB_STACK.replace(handing_out, f"if True:\n    answer = {stuck!r}\n    code = 77\nelif False:"),
    )
    (env.root / "fill-plan.json").write_text("[]", encoding="utf-8")

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code == 1, out.stderr
    assert out.result is not None
    notes = [line["note"] for line in out.result["lines"] if line["phase"] == "build"]
    assert len(notes) == 2, out.result["lines"]
    for note in notes:
        assert note.startswith("not started by this node; the node agent exited 1: no task left can start"), note
        assert note.endswith("L1, L2"), note


def test_run_refuses_a_pull_run_id_that_is_not_its_worker_name(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    out = env.go(
        RUN_LIST,
        extra=[
            "--shard-plan",
            str(plan),
            "--pull",
            "--dry-run",
            "--run-id",
            "pr-1234.rome+gpu",
        ],
    )
    assert out.code == 2, out.stderr
    assert "--pull needs a --run-id of at most 64 letters, digits, '.', '_' and '-'" in out.stderr

    longer = RunEnv.create(tmp_path / "long", '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    long_plan = _pull_plan(
        longer.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    refused = longer.go(
        RUN_LIST,
        extra=[
            "--shard-plan",
            str(long_plan),
            "--pull",
            "--dry-run",
            "--run-id",
            "a" + ("b" * 63) + "c",
        ],
    )
    assert refused.code == 2, refused.stderr
    assert "--pull needs a --run-id of at most 64 letters, digits, '.', '_' and '-'" in refused.stderr

    kept = RunEnv.create(tmp_path / "kept", '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    kept_plan = _pull_plan(
        kept.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    accepted = kept.go(
        RUN_LIST,
        extra=["--shard-plan", str(kept_plan), "--pull", "--dry-run", "--run-id", "a" * 64],
    )
    assert accepted.code == 0, accepted.stderr


def test_run_pull_admits_the_sum_of_the_shard_footprints(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_ADMISSION, RUN_LIST, RunEnv

    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull", "--dry-run"])
    assert out.code == 0, out.stderr
    text = out.stdout.decode("utf-8")
    assert "--footprint 333" in text, text
    assert "--footprint 111" not in text and "--footprint 222" not in text, text
    assert text.count("--footprint") == 1, text


def test_run_pull_admits_twice_the_default_when_footprints_are_absent(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_ADMISSION, RUN_LIST, RunEnv

    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    plan = env.root / "saved-shards"
    plan.mkdir()
    (plan / "saved-01.list").write_text("Foo-1.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "saved-02.list").write_text("Bar-2.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "plan.json").write_text(
        '{"prelude":{"file":null},"shards":['
        '{"name":"saved-01","file":"saved-01.list"},'
        '{"name":"saved-02","file":"saved-02.list"}]}',
        encoding="utf-8",
    )
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull", "--dry-run"])
    assert out.code == 0, out.stderr
    text = out.stdout.decode("utf-8")
    assert "--footprint 1000" in text, text
    assert text.count("--footprint") == 1, text


def test_run_refuses_pull_when_one_task_names_two_lines(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST, RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L1", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(json.dumps([{"id": "L1", "cores": 3}]), encoding="utf-8")

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull"])
    assert out.code != 0, out.stderr
    assert "task L1" in out.stderr and "names two lines" in out.stderr, out.stderr
    assert env.calls("eb.calls") == []


def _two_line_pull_env(tmp_path: Path):
    from test_run_and_lifecycle import RunEnv

    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    plan = _pull_plan(
        env.root,
        [
            {"id": "L1", "text": "Foo-1.0-foss-2025a.eb"},
            {"id": "L2", "text": "Bar-2.0-foss-2025a.eb"},
        ],
    )
    write_exec(env.stubs / "eb-stack", PULL_EB_STACK)
    (env.root / "fill-plan.json").write_text(
        json.dumps([{"id": "L1", "cores": 3}, {"id": "L2", "cores": 5}]), encoding="utf-8"
    )
    return env, plan


def _fill_calls(env) -> list[str]:
    return [line for line in env.calls("eb-stack.calls") if line.startswith("fill ")]


def test_run_pulls_a_shard_plan_with_a_schedule_by_default(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST

    env, plan = _two_line_pull_env(tmp_path)
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan)])
    assert out.code == 0, out.stderr
    built = sorted(line.split(" ")[0] for line in env.calls("eb.calls"))
    assert built == ["Bar-2.0-foss-2025a.eb", "Foo-1.0-foss-2025a.eb"], built
    fills = _fill_calls(env)
    assert len(fills) >= 2, fills
    assert f"--plan-dir {plan}" in fills[0] and "--worker " in fills[0], fills[0]
    assert sum(line.count("--done ") for line in fills) == 2, fills
    said = out.stdout.decode("utf-8", "replace") + out.stderr
    assert "one node agent pulls its tasks" in said, said
    assert out.result is not None
    assert out.result["sharded"] is True
    assert out.result["counts"]["success"] == 2


def test_run_static_builds_the_units_of_a_plan_with_a_schedule(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST

    env, plan = _two_line_pull_env(tmp_path)
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--static"])
    assert out.code == 0, out.stderr
    built = sorted(line.split(" ")[0] for line in env.calls("eb.calls"))
    assert built == ["Bar-2.0-foss-2025a.eb", "Foo-1.0-foss-2025a.eb"], built
    assert _fill_calls(env) == []
    said = out.stdout.decode("utf-8", "replace") + out.stderr
    assert "one node agent pulls its tasks" not in said, said
    assert out.result is not None
    assert out.result["sharded"] is True
    assert out.result["counts"]["success"] == 2


def test_run_without_a_schedule_builds_the_units_and_names_the_reason(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST

    env, plan = _two_line_pull_env(tmp_path)
    (plan / "schedule.json").unlink()
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan)])
    assert out.code == 0, out.stderr
    built = sorted(line.split(" ")[0] for line in env.calls("eb.calls"))
    assert built == ["Bar-2.0-foss-2025a.eb", "Foo-1.0-foss-2025a.eb"], built
    assert _fill_calls(env) == []
    said = out.stdout.decode("utf-8", "replace") + out.stderr
    assert "it has no schedule.json for a pulled run" in said, said
    assert out.result is not None
    assert out.result["counts"]["success"] == 2


def test_run_default_keeps_the_units_when_the_run_id_is_no_worker_name(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST

    env, plan = _two_line_pull_env(tmp_path)
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--run-id", "pr-1234.rome+gpu"])
    assert out.code == 0, out.stderr
    assert _fill_calls(env) == []
    said = out.stdout.decode("utf-8", "replace") + out.stderr
    assert "a pulled run needs a run id" in said, said
    assert out.result is not None
    assert out.result["counts"]["success"] == 2


def test_run_refuses_pull_with_static(tmp_path: Path) -> None:
    from test_run_and_lifecycle import RUN_LIST

    env, plan = _two_line_pull_env(tmp_path)
    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan), "--pull", "--static"])
    assert out.code == 2, out.stderr
    assert "--pull and --static" in out.stderr, out.stderr
    assert env.calls("eb.calls") == []

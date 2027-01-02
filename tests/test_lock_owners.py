"""The hook of `exec lock-hook` names the eb process behind a lock, and
`exec clear-locks` removes a lock when that process has ended."""

from __future__ import annotations

import fcntl
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

import pytest

from helpers import REPO_ROOT, run_bin
from test_exec_steps_and_ops import JOB, LockTree

# Takes a lock the way EasyBuild does, runs the hook, and drops the lock when a
# line arrives. EasyBuild itself is replaced by the two names the hook uses.
FAKE_EB = """
import os, shutil, sys, types

hook, software, name = sys.argv[1:]
filetools = types.ModuleType("easybuild.tools.filetools")
filetools.global_lock_names = set()
filetools.det_lock_path = lambda n: os.path.join(software, ".locks", n + ".lock")
tools = types.ModuleType("easybuild.tools")
tools.filetools = filetools
sys.modules.update({"easybuild": types.ModuleType("easybuild"), "easybuild.tools": tools})

class App:
    class log:
        warning = staticmethod(lambda text, *args: print(text % args, flush=True))

hooks = {"__name__": "hooks"}
with open(hook) as source:
    exec(compile(source.read(), hook, "exec"), hooks)
lock = filetools.det_lock_path(name)
os.makedirs(lock)
filetools.global_lock_names.add(name)
if os.environ.get("READ_ONLY"):
    os.chmod(os.path.dirname(lock), 0o555)
hooks["pre_fetch_hook"](App())
print("ready", flush=True)
sys.stdin.readline()
shutil.rmtree(lock)
"""


class Build:
    """A process that holds one lock."""

    def __init__(self, hook: Path, software: Path, name: str, **env: str) -> None:
        clean = {k: v for k, v in os.environ.items() if not k.startswith("SLURM_")}
        self.process = subprocess.Popen(
            [sys.executable, "-c", FAKE_EB, hook, software, name],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            env=clean | env,
        )
        self.lock = software / ".locks" / f"{name}.lock"
        self.said = self.process.stdout.readline()

    @property
    def who(self) -> str:
        return f"eb process {self.process.pid} on {socket.gethostname()}"

    def kill(self) -> None:
        self.process.kill()
        self.process.wait()

    def end(self) -> int:
        self.process.communicate("\n")
        return self.process.returncode


@pytest.fixture
def start(tmp_path: Path):
    """Start builds with the hook that the program prints."""
    printed = run_bin("eb-pipeline", ["exec", "lock-hook"])
    assert printed.returncode == 0, printed.stderr
    hook = tmp_path / "eb_lock_owner.py"
    hook.write_text(printed.stdout, encoding="utf-8")
    builds: list[Build] = []

    def one(software: Path, name: str, **env: str) -> Build:
        builds.append(Build(hook, software, name, **env))
        return builds[-1]

    yield one
    for build in builds:
        build.kill()


def names(locks: Path) -> list[str]:
    return sorted(os.listdir(locks))


def foreign_lock(locks: Path, name: str, job: str | None) -> Path:
    """A lock whose process ran on another machine and has its file unlocked."""
    lock = locks / f"{name}.lock"
    lock.mkdir(parents=True)
    file = locks / f".eb-node7-42-{name}"
    record = {"host": "node7", "boot": "another", "pid": 42, "job": job}
    file.write_text(json.dumps(record), encoding="utf-8")
    (lock / "owner").symlink_to(f"../{file.name}")
    return lock


def test_the_printed_hook_is_the_one_in_the_repository() -> None:
    printed = run_bin("eb-pipeline", ["exec", "lock-hook"])
    source = REPO_ROOT / "share" / "hooks" / "eb_lock_owner.py"
    assert printed.stdout == source.read_text(encoding="utf-8")
    assert run_bin("eb-pipeline", ["exec", "lock-hook", "extra"]).returncode == 2


def test_a_lock_stays_as_long_as_its_own_process_runs(tmp_path: Path, start) -> None:
    # A live build job holds neither lock, and no job has to be asked about.
    tree = LockTree(tmp_path, f"501:{JOB}\\n", 0)
    sw = tree.path("a/b/software")
    live = start(sw, "live", SLURM_JOB_ID="612", SLURM_ARRAY_JOB_ID="600", SLURM_ARRAY_TASK_ID="3")
    dead = start(sw, "dead")
    dead.kill()
    assert dead.lock.is_dir()

    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert f"kept {live.lock}: {live.who} (job 600_3) holds it" in out.stderr
    assert f"removed {dead.lock}: {dead.who} has ended" in out.stderr
    assert not dead.lock.exists()
    assert len(names(sw / ".locks")) == 2, names(sw / ".locks")

    live.kill()
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert names(sw / ".locks") == []
    assert tree.calls() == ""


def test_the_file_of_a_process_has_a_record_lock(tmp_path: Path, start) -> None:
    # GPFS shows a record lock on every node, and a flock on its own node only.
    build = start(tmp_path / "a/b/software", "one")
    with (build.lock / "owner").open("r+") as file:
        with pytest.raises(BlockingIOError):
            fcntl.lockf(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        build.kill()
        fcntl.lockf(file, fcntl.LOCK_EX | fcntl.LOCK_NB)


@pytest.mark.parametrize("foreign", [False, True])
def test_an_ended_process_frees_each_of_its_locks(tmp_path: Path, start, foreign: bool) -> None:
    # A live build job would keep a lock that links to no process.
    tree = LockTree(tmp_path, f"501:{JOB}\\n", 0)
    sw = tree.path("a/b/software")
    if foreign:
        first = foreign_lock(sw / ".locks", "one", "600")
    else:
        build = start(sw, "one")
        build.kill()
        first = build.lock
    second = sw / ".locks" / "two.lock"
    second.mkdir()
    (second / "owner").symlink_to(os.readlink(first / "owner"))
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert names(sw / ".locks") == [], out.stderr


def test_a_held_lock_stops_an_admission_that_requires_clear(tmp_path: Path, start) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    build = start(sw, "one")
    args = ["exec", "clear-locks", "--require-clear", "--job-name", JOB, "--squeue", tree.squeue]
    env = {"EASYBUILD_INSTALLPATH_SOFTWARE": str(sw), "SLURM_JOB_ID": None}
    assert run_bin("eb-pipeline", args, env=env).returncode == 75
    build.kill()
    assert run_bin("eb-pipeline", args, env=env).returncode == 0


def test_a_build_that_ends_by_itself_leaves_nothing(tmp_path: Path, start) -> None:
    sw = tmp_path / "a/b/software"
    build = start(sw, "one")
    assert (build.lock / "owner").is_symlink()
    assert build.end() == 0
    assert names(sw / ".locks") == []


def test_a_build_goes_on_when_it_cannot_be_named(tmp_path: Path, start) -> None:
    sw = tmp_path / "a/b/software"
    build = start(sw, "one", READ_ONLY="1")
    assert build.said.startswith(f"lock {build.lock} has no link to its eb process: "), build.said
    os.chmod(sw / ".locks", 0o755)
    assert names(build.lock) == []
    assert build.end() == 0


@pytest.mark.parametrize(
    ("job", "jobs", "code", "stays"),
    [
        ("600", "600:other\\n", 0, "may hold it, because its job is alive"),
        ("600", "601:other\\n", 0, None),
        ("600", "", 1, "cannot tell whether a build job holds the locks"),
        (None, "", 0, "this file system does not show the locks of other nodes"),
    ],
)
def test_slurm_settles_a_lock_made_on_another_machine(
    tmp_path: Path, job: str | None, jobs: str, code: int, stays: str | None
) -> None:
    tree = LockTree(tmp_path, jobs, code)
    sw = tree.path("a/b/software")
    lock = foreign_lock(sw / ".locks", "one", job)
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    if stays is None:
        assert names(sw / ".locks") == [], out.stderr
    else:
        assert stays in out.stderr, out.stderr
        assert names(sw / ".locks") == [".eb-node7-42-one", "one.lock"]
        assert names(lock) == ["owner"]


@pytest.mark.parametrize("target", ["/etc/passwd", "../other.lock", "../.eb-a/../../../etc/passwd"])
def test_a_link_from_somewhere_else_is_content_of_the_lock(tmp_path: Path, target: str) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    lock = sw / ".locks" / "one.lock"
    lock.mkdir(parents=True)
    (lock / "owner").symlink_to(target)
    out = tree.clear(sw)
    assert out.returncode == 1, out.stderr
    assert "Directory not empty" in out.stderr
    assert os.readlink(lock / "owner") == target


def test_a_lock_without_its_file_follows_the_queue(tmp_path: Path) -> None:
    sw = tmp_path / "a/b/software"
    for jobs, left in ((f"501:{JOB}\\n", ["one.lock"]), ("", [])):
        tree = LockTree(tmp_path, jobs, 0)
        if not (sw / ".locks").exists():
            foreign_lock(sw / ".locks", "one", "600")
            (sw / ".locks" / ".eb-node7-42-one").unlink()
        out = tree.clear(sw)
        assert out.returncode == 0, out.stderr
        assert names(sw / ".locks") == left, out.stderr


def test_other_content_keeps_a_dead_lock_whole(tmp_path: Path, start) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    build = start(sw, "one")
    (build.lock / "note").write_text("mine", encoding="utf-8")
    build.kill()
    out = tree.clear(sw)
    assert out.returncode == 1, out.stderr
    assert names(build.lock) == ["note", "owner"]
    assert (build.lock / "owner").exists(), "the link still names its file"


def test_files_of_ended_processes_go_and_others_stay(tmp_path: Path, start) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("a/b/software")
    locks = sw / ".locks"
    gone, running = start(sw, "gone"), start(sw, "running")
    for build in (gone, running):
        (build.lock / "owner").unlink()
        build.lock.rmdir()
    gone.kill()
    (locks / ".eb-starting").touch()
    (locks / ".other").write_text("x", encoding="utf-8")
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    left = names(locks)
    assert ".eb-starting" in left and ".other" in left, left
    assert [n for n in left if f"-{running.process.pid}-" in n], left
    assert not [n for n in left if f"-{gone.process.pid}-" in n], left

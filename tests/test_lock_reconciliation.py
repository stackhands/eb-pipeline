"""An uncertain queue or a different installation lock cannot authorize cleanup."""

from pathlib import Path

import pytest

from helpers import write_exec
from test_exec_steps_and_ops import JOB, LockTree, eb, sh_quote


@pytest.mark.parametrize(
    "answer",
    [
        "600:other\\nnot a row\\n",
        "CLUSTER: example\\n",
        ":other\\n",
        "invalid:other\\n",
        "12_3x:other\\n",
        "800:\\n",
        "900:   \\n",
    ],
)
def test_incomplete_success_keeps_the_lock(tmp_path: Path, answer: str) -> None:
    tree = LockTree(tmp_path, answer, 0)
    sw = tree.path("example/site/software")
    lock = sw / ".locks/Library.lock"
    lock.mkdir(parents=True)
    before = lock.stat()
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert lock.is_dir() and lock.stat().st_ino == before.st_ino
    assert str(lock) in out.stderr
    assert len(tree.calls().splitlines()) == 1


@pytest.mark.parametrize("task", ["901_23", "902+1"])
def test_only_a_recognized_live_name_blocks_cleanup(tmp_path: Path, task: str) -> None:
    tree = LockTree(tmp_path, f"{task}:{JOB}\\n", 0)
    sw = tree.path("example/site/software")
    lock = sw / ".locks/Library.lock"
    lock.mkdir(parents=True)
    out = tree.clear(sw)
    assert out.returncode == 0 and lock.is_dir(), out.stderr
    assert task in out.stderr
    unrelated = LockTree(tmp_path, f"{task}:other:phase\\n", 0)
    out = unrelated.clear(sw)
    assert out.returncode == 0 and not lock.exists(), out.stderr


def test_replace_lock_while_querying_scheduler(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("example/site/software")
    lock = sw / ".locks/Library.lock"
    old = lock.with_suffix(".retained")
    lock.mkdir(parents=True)
    stale = lock.stat()
    write_exec(
        tree.squeue,
        "#!/bin/sh\nset -eu\n"
        f"mv {sh_quote(lock)} {sh_quote(old)}\n"
        f"mkdir {sh_quote(lock)}\n",
    )
    out = tree.clear(sw)
    assert out.returncode == 0, out.stderr
    assert old.stat().st_ino == stale.st_ino
    assert lock.is_dir() and lock.stat().st_ino != stale.st_ino
    assert str(lock) in out.stderr


def test_a_nonempty_lock_is_never_removed_recursively(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, "", 0)
    sw = tree.path("example/site/software")
    lock = sw / ".locks/Library.lock"
    lock.mkdir(parents=True)
    marker = lock / "record"
    marker.write_bytes(b"retained")
    out = tree.clear(sw)
    assert out.returncode == 1, out.stderr
    assert marker.read_bytes() == b"retained"
    assert str(lock) in out.stderr


def test_busy_release_waits_for_an_independent_retry(tmp_path: Path) -> None:
    """The holder can die between an initial cleanup and a later build."""
    sw = tmp_path / "example/release/software"
    lock = sw / ".locks/Library.lock"
    lock.mkdir(parents=True)
    before = lock.stat()

    def check(tree: LockTree):
        return eb(
            "exec",
            "clear-locks",
            "--require-clear",
            "--squeue",
            str(tree.squeue),
            "--job-name",
            JOB,
            env={"EASYBUILD_INSTALLPATH_SOFTWARE": str(sw), "SLURM_JOB_ID": "831"},
        )

    for answer, status in ((f"832:{JOB}\\n", 0), ("incomplete\\n", 0), ("", 1)):
        out = check(LockTree(tmp_path, answer, status))
        assert out.returncode == 75, out.stderr
        assert lock.is_dir() and lock.stat().st_ino == before.st_ino
        assert str(lock) in out.stderr
        if answer.startswith("832:"):
            assert "832" in out.stderr and JOB in out.stderr
    tree = LockTree(tmp_path, "", 0)
    out = check(tree)
    assert out.returncode == 0 and not lock.exists(), out.stderr
    calls = tree.calls()
    out = check(tree)
    assert out.returncode == 0 and tree.calls() == calls, out.stderr


def test_an_empty_build_name_never_authorizes_removal(tmp_path: Path) -> None:
    tree = LockTree(tmp_path, f"700:{JOB}\\n", 0)
    sw = tree.path("example/site/software")
    lock = sw / ".locks/Library.lock"
    lock.mkdir(parents=True)
    for name in ("", "  ", f" {JOB}"):
        out = eb(
            "exec",
            "clear-locks",
            "--squeue",
            str(tree.squeue),
            "--job-name",
            name,
            env={"EASYBUILD_INSTALLPATH_SOFTWARE": str(sw)},
        )
        assert out.returncode == 2 and lock.is_dir(), out.stderr
    assert not tree.calls()

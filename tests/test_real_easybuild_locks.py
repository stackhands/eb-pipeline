"""EASYBUILD_REAL-gated test: the lock hook in an unmodified EasyBuild.

EASYBUILD_REAL names the `eb` program. EasyBuild also needs Lmod, through
LMOD_CMD or on PATH."""

from __future__ import annotations

import hashlib
import os
import signal
import subprocess
import time
from pathlib import Path

import pytest

from helpers import run_bin
from test_exec_steps_and_ops import JOB, LockTree

pytestmark = pytest.mark.skipif(
    not os.environ.get("EASYBUILD_REAL"),
    reason="EASYBUILD_REAL names no eb program",
)

# The build stops inside its installation until the file `go` exists.
EASYCONFIG = """\
easyblock = 'Binary'
name = 'lockdemo'
version = '1'
homepage = 'https://example.invalid'
description = 'fixture'
toolchain = SYSTEM
sources = ['lockdemo-1.txt']
checksums = ['{digest}']
postinstallcmds = [': > {ready}; while [ ! -e {go} ]; do sleep 0.1; done']
sanity_check_paths = {{'files': ['lockdemo-1.txt'], 'dirs': []}}
moduleclass = 'tools'
"""


def test_the_lock_of_a_real_build_ends_with_its_process(tmp_path: Path) -> None:
    source = tmp_path / "lockdemo-1.txt"
    source.write_text("fixture\n", encoding="utf-8")
    ready, go = tmp_path / "ready", tmp_path / "go"
    recipe = tmp_path / "lockdemo-1.eb"
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    recipe.write_text(EASYCONFIG.format(digest=digest, ready=ready, go=go), encoding="utf-8")
    hook = tmp_path / "eb_lock_owner.py"
    hook.write_text(run_bin("eb-pipeline", ["exec", "lock-hook"]).stdout, encoding="utf-8")
    prefix = tmp_path / "site"
    locks = prefix / "software" / ".locks"
    command = [os.environ["EASYBUILD_REAL"], recipe, f"--hooks={hook}", f"--prefix={prefix}"]
    command += [f"--sourcepath={tmp_path}", f"--tmpdir={tmp_path}", "--modules-tool=Lmod"]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("EASYBUILD_", "SLURM_"))}
    log = tmp_path / "eb.log"

    def build() -> subprocess.Popen:
        with log.open("w") as out:
            return subprocess.Popen(command, stdout=out, stderr=out, env=env, start_new_session=True)

    def until(condition, what: str) -> None:
        end = time.monotonic() + 120
        while not condition():
            assert time.monotonic() < end, f"{what}: {log.read_text()}"
            time.sleep(0.1)

    tree = LockTree(tmp_path, f"501:{JOB}\\n", 0)
    eb = build()
    try:
        until(ready.exists, "the build did not reach its installation")
        lock = next(locks.glob("*.lock"))
        out = tree.clear(prefix / "software")
        assert out.returncode == 0, out.stderr
        assert f"kept {lock}: eb process " in out.stderr, out.stderr
        assert lock.is_dir()
    finally:
        os.killpg(eb.pid, signal.SIGKILL)
        eb.wait()

    assert lock.is_dir(), "EasyBuild leaves the lock of a killed build"
    out = tree.clear(prefix / "software")
    assert out.returncode == 0, out.stderr
    assert f"removed {lock}: eb process " in out.stderr, out.stderr
    assert sorted(os.listdir(locks)) == []
    assert tree.calls() == ""

    go.touch()
    again = build()
    until(lambda: again.poll() is not None, "the second build did not end")
    assert again.returncode == 0, log.read_text()
    assert sorted(os.listdir(locks)) == [], "a build that ends by itself leaves nothing"

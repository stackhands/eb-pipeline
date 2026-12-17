"""Black-box CLI behavioral contracts for ``eb-cvmfs``.

Ports ``tests/cvmfs.rs``, ``tests/cvmfs_metrics_file.rs``, and the ``eb-cvmfs``
cases of ``tests/non_regular_inputs.rs``, ``tests/stdout_write_errors.rs``,
``tests/path_utf8.rs``, and ``tests/standalone_output.rs``.
"""

from __future__ import annotations

import errno
import gzip
import hashlib
import io
import os
import re
import select
import signal
import stat
import subprocess
import tarfile
import threading
import time
from collections.abc import Mapping, Sequence
from contextlib import contextmanager
from pathlib import Path

import pytest

from helpers import (
    REPO_ROOT,
    ReadyFifo,
    bin_path,
    clean_env,
    closed_stdout_fd,
    run_bin,
    run_bin_bytes,
    write_exec,
)

# proc(5): fields after "comm) " start at field 3 (state).
# Index 2 is pgrp (field 5) and index 19 is starttime (field 22).
_PROC_PGRP = 2
_PROC_START = 19

HISTORICAL_CALLS = (
    "list\n"
    "transaction repo.example\n"
    "sync --delete\n"
    "publish repo.example\n"
)

CVMFS_SERVER = r"""#!/bin/sh
echo "$*" >> "$CALLS"
case "$1" in
  list)
    if [ -n "${STUB_IN_TRANSACTION:-}" ]; then
      echo "$REPOSITORY (stratum0 / local) - in transaction"
    else
      echo "$REPOSITORY (stratum0 / local) - healthy"
    fi
    exit "${STUB_LIST_EXIT:-0}"
    ;;
  transaction) [ -n "${STUB_TRANSACTION_DELAY:-}" ] && /bin/sleep "$STUB_TRANSACTION_DELAY"; exit "${STUB_TRANSACTION_EXIT:-0}" ;;
  publish)
    if [ -n "${STUB_PUBLISH_GROUP:-}" ]; then
      set -- $(/bin/cat /proc/$$/stat)
      echo "$$ ${5}" > "$STUB_PUBLISH_GROUP"
    fi
    if [ -n "${STUB_PUBLISH_CHILD_IDENTITY:-}" ]; then
      trap '' TERM
      /bin/sh -c 'trap "" TERM; set -- $(/bin/cat /proc/$$/stat); echo "$$ ${22}" > "$STUB_PUBLISH_CHILD_IDENTITY"; exec /bin/sleep 30' &
      wait
    fi
    [ -n "${STUB_PUBLISH_DELAY:-}" ] && /bin/sleep "$STUB_PUBLISH_DELAY"
    exit "${STUB_PUBLISH_EXIT:-0}"
    ;;
  check)
    if [ -n "${STUB_CHECK_GROUP:-}" ]; then
      set -- $(/bin/cat /proc/$$/stat)
      echo "$$ ${5}" > "$STUB_CHECK_GROUP"
    fi
    if [ -n "${STUB_CHECK_CHILD_IDENTITY:-}" ]; then
      trap '' TERM
      /bin/sh -c 'trap "" TERM; set -- $(/bin/cat /proc/$$/stat); echo "$$ ${22}" > "$STUB_CHECK_CHILD_IDENTITY"; exec /bin/sleep 30' &
      wait
    fi
    [ -n "${STUB_CHECK_DELAY:-}" ] && /bin/sleep "$STUB_CHECK_DELAY"
    exit "${STUB_CHECK_EXIT:-0}"
    ;;
  abort) [ -n "${STUB_ABORT_DELAY:-}" ] && /bin/sleep "$STUB_ABORT_DELAY"; exit "${STUB_ABORT_EXIT:-0}" ;;
esac
exit 99
"""

SYNC_SCRIPT = r"""#!/bin/sh
echo "sync $*" >> "$CALLS"
[ -n "${SYNC_DELAY:-}" ] && /bin/sleep "$SYNC_DELAY"
[ -n "${REMOVE_SERVER:-}" ] && /bin/rm -f "$BIN/cvmfs_server"
exit "${SYNC_EXIT:-0}"
"""

VERIFY_SCRIPT = r"""#!/bin/sh
echo "verify $*" >> "$CALLS"
echo verify-stdout
echo verify-stderr >&2
if [ -n "${VERIFY_CHILD_IDENTITY:-}" ]; then
  trap '' TERM
  /bin/sh -c 'trap "" TERM; set -- $(/bin/cat /proc/$$/stat); echo "$$ ${22}" > "$VERIFY_CHILD_IDENTITY"; exec /bin/sleep 30' &
  wait
fi
[ -n "${VERIFY_DELAY:-}" ] && /bin/sleep "$VERIFY_DELAY"
exit "${VERIFY_EXIT:-0}"
"""

SYNC_GROUP_SCRIPT = r"""#!/bin/sh
echo "sync $*" >> "$CALLS"
set -- $(/bin/cat /proc/$$/stat)
echo "$$ ${5}" > "$GROUP"
"""

SYNC_TIMEOUT_SCRIPT = r"""#!/bin/sh
echo "sync $*" >> "$CALLS"
trap '' TERM
/bin/sh -c 'trap "" TERM; set -- $(/bin/cat /proc/$$/stat); echo "$$ ${22}" > "$CHILD_IDENTITY"; exec /bin/sleep 30' &
wait
"""

SYNC_SIGNAL_SCRIPT = r"""#!/bin/sh
echo "sync $*" >> "$CALLS"
kill -TERM "$$"
"""

SYNC_LOCK_SCRIPT = r"""#!/bin/sh
echo "sync $*" >> "$CALLS"
if [ -n "${SYNC_READY_FIFO:-}" ]; then
  printf x > "$SYNC_READY_FIFO"
  read _ < "$SYNC_RELEASE"
fi
"""

SHELL_VERIFY = "printf 'verify shell\\n' >> \"$CALLS\" && true"


def _package_version() -> str:
    text = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    assert match is not None, "could not find .version in build.zig.zon"
    return match.group(1)


def _help_text() -> str:
    return (REPO_ROOT / "zig/help/eb-cvmfs-help.txt").read_text(encoding="utf-8")


def historical_dry_run(sync: str) -> str:
    return (
        "cvmfs_server list\n"
        "cvmfs_server transaction repo.example\n"
        f"{sync} --delete\n"
        "cvmfs_server publish repo.example\n"
        "# on sync failure: cvmfs_server abort -f repo.example\n"
    )


def timeout_stderr(phase: str) -> str:
    return (
        f"{phase} command timed out after 1 second; "
        "sent TERM, waited 1 second, then sent KILL"
    )


def sample(text: str, family: str) -> float | None:
    prefix = f"{family}{{"
    for line in text.splitlines():
        if line.startswith(prefix):
            try:
                return float(line.split()[-1])
            except ValueError:
                return None
    return None


def parse_proc_stat(stat_text: str) -> tuple[str, int] | None:
    try:
        _, rest = stat_text.rsplit(") ", 1)
    except ValueError:
        return None
    fields = rest.split()
    if len(fields) <= _PROC_START:
        return None
    state = fields[0]
    if len(state) != 1:
        return None
    try:
        start_time = int(fields[_PROC_START])
    except ValueError:
        return None
    return (state, start_time)


def proc_after_comm(pid: int | None = None) -> list[str] | None:
    path = "/proc/self/stat" if pid is None else f"/proc/{pid}/stat"
    try:
        stat_text = Path(path).read_text(encoding="utf-8")
    except OSError:
        return None
    try:
        _, rest = stat_text.rsplit(") ", 1)
    except ValueError:
        return None
    return rest.split()


def current_process_group() -> str:
    fields = proc_after_comm()
    assert fields is not None and len(fields) > _PROC_PGRP
    return fields[_PROC_PGRP]


def same_live_process(pid: int, start_time: int) -> bool:
    try:
        stat_text = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
    except OSError:
        return False
    parsed = parse_proc_stat(stat_text)
    if parsed is None:
        return False
    state, current = parsed
    return state != "Z" and current == start_time


def assert_descendant_dead(identity: Path, grace: float = 0.5) -> None:
    pid_s, start_s = identity.read_text(encoding="utf-8").strip().split(" ", 1)
    pid = int(pid_s)
    start_time = int(start_s)
    deadline = time.monotonic() + grace
    alive = same_live_process(pid, start_time)
    while alive and time.monotonic() < deadline:
        time.sleep(0.01)
        alive = same_live_process(pid, start_time)
    if alive:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    assert not alive, f"descendant {pid} survived timeout"


def assert_no_tmp(root: Path) -> None:
    names = [entry.name for entry in root.iterdir()]
    assert not any(name.endswith(".tmp") or ".tmp." in name for name in names), names


def text_of(data: bytes | str | None) -> str:
    if data is None:
        return ""
    if isinstance(data, bytes):
        return data.decode("utf-8", errors="replace")
    return data


def eb(
    args: Sequence[str],
    *,
    env: Mapping[str, str] | None = None,
    cwd: Path | None = None,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[str]:
    return run_bin("eb-cvmfs", args, env=env, cwd=cwd, timeout=timeout)


def popen_eb(
    args: Sequence[str],
    env: Mapping[str, str],
) -> subprocess.Popen[str]:
    return subprocess.Popen(
        [os.fspath(bin_path("eb-cvmfs")), *args],
        env=clean_env(env, strip_eessi=True, strip_pipeline_vars=True),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def run_umask(
    args: Sequence[str],
    env: Mapping[str, str],
    *,
    umask: int = 0o077,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [os.fspath(bin_path("eb-cvmfs")), *args],
        env=clean_env(env, strip_eessi=True, strip_pipeline_vars=True),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
        umask=umask,
        check=False,
    )


@contextmanager
def write_fd(kind: str):
    if kind == "full":
        fd = os.open("/dev/full", os.O_WRONLY)
    elif kind == "pipe":
        fd = closed_stdout_fd()
    else:
        raise AssertionError(kind)
    try:
        yield fd
    finally:
        os.close(fd)


def canonical_stdout_error(stderr: str) -> str | None:
    marker = "cannot write stdout:"
    found = None
    for line in stderr.splitlines():
        index = line.find(marker)
        if index >= 0:
            found = line[index:]
    return found


def process_has_file_open(pid: int, path: Path) -> bool:
    target = path.resolve()
    fd_dir = Path(f"/proc/{pid}/fd")
    try:
        entries = list(fd_dir.iterdir())
    except OSError:
        return False
    for entry in entries:
        try:
            linked = Path(os.readlink(entry))
        except OSError:
            continue
        if linked == target:
            return True
        try:
            if linked.resolve() == target:
                return True
        except OSError:
            continue
    return False


def wait_ready(
    ready: ReadyFifo,
    proc: subprocess.Popen[str] | None = None,
    timeout: float = 10.0,
) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc is not None and proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            raise AssertionError(
                f"process exited ({proc.returncode}) before signaling readiness: {err or out}"
            )
        remaining = max(0.0, min(0.05, deadline - time.monotonic()))
        readable, _, _ = select.select([ready._fd], [], [], remaining)
        if readable:
            ready.wait()
            return
    raise AssertionError("sync did not signal readiness")


def write_fifo(path: Path, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    fd = -1
    try:
        while True:
            try:
                fd = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
                break
            except OSError as exc:
                if exc.errno != errno.ENXIO or time.monotonic() >= deadline:
                    raise AssertionError(f"timed out opening FIFO {path}: {exc}") from exc
                time.sleep(0.01)
        written = os.write(fd, b"x\n")
        assert written == 2, f"short write to FIFO {path}: {written}"
    finally:
        if fd >= 0:
            os.close(fd)


def manifest_for(root: Path, name: str, id_type: str) -> Path:
    digest = hashlib.sha256((root / "ingest" / name).read_bytes()).hexdigest()
    path = root / "manifest.json"
    path.write_text(
        "{\n"
        '  "directory": "ingest",\n'
        f'  "name": "{name}",\n'
        f'  "sha256": "{digest}",\n'
        f'  "uid_type": "{id_type}",\n'
        f'  "gid_type": "{id_type}"\n'
        "}\n",
        encoding="utf-8",
    )
    return path


def write_archive(root: Path, *, explicit_dir: bool) -> Path:
    ingest = root / "ingest"
    ingest.mkdir(exist_ok=True)
    archive = ingest / "cache.tar"
    payload = b"hi\n"
    with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as tar:
        if explicit_dir:
            dir_info = tarfile.TarInfo("pkg")
            dir_info.type = tarfile.DIRTYPE
            dir_info.mode = 0o755
            dir_info.uid = 0
            dir_info.gid = 0
            dir_info.mtime = 0
            tar.addfile(dir_info)
        file_info = tarfile.TarInfo("pkg/file")
        file_info.type = tarfile.REGTYPE
        file_info.mode = 0o644
        file_info.uid = 0
        file_info.gid = 0
        file_info.mtime = 0
        file_info.size = len(payload)
        tar.addfile(file_info, io.BytesIO(payload))
    return manifest_for(root, "cache.tar", "i32")


class Fixture:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.root.mkdir(parents=True, exist_ok=True)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.calls_path = root / "calls"
        self.sync = root / "sync"
        self.verify = root / "verify"
        write_exec(self.bin / "cvmfs_server", CVMFS_SERVER)
        write_exec(self.sync, SYNC_SCRIPT)
        write_exec(self.verify, VERIFY_SCRIPT)

    def base_env(self, extra: Mapping[str, str] | None = None) -> dict[str, str]:
        env = {
            "PATH": os.fspath(self.bin),
            "BIN": os.fspath(self.bin),
            "CALLS": os.fspath(self.calls_path),
            "REPOSITORY": "repo.example",
        }
        if extra:
            env.update(extra)
        return env

    def argv(
        self,
        *,
        manifest: Path | None = None,
        metrics: Path | None = None,
        extra: Sequence[str] = (),
        verify: str | None = None,
        repository: str = "repo.example",
        sync: Path | None = None,
        sync_args: Sequence[str] = ("--delete",),
        tail: Sequence[str] = (),
    ) -> list[str]:
        args: list[str] = []
        if manifest is not None:
            args.extend(["--archive-manifest", os.fspath(manifest)])
        if metrics is not None:
            args.extend(["--metrics-file", os.fspath(metrics)])
        args.extend(extra)
        if verify is not None:
            args.extend(["--verify-cmd", verify])
        args.extend([repository, "--", os.fspath(sync or self.sync)])
        args.extend(sync_args)
        args.extend(tail)
        return args

    def run(
        self,
        *,
        manifest: Path | None = None,
        metrics: Path | None = None,
        extra: Sequence[str] = (),
        verify: str | None = None,
        repository: str = "repo.example",
        sync: Path | None = None,
        sync_args: Sequence[str] = ("--delete",),
        tail: Sequence[str] = (),
        env: Mapping[str, str] | None = None,
        cwd: Path | None = None,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        return eb(
            self.argv(
                manifest=manifest,
                metrics=metrics,
                extra=extra,
                verify=verify,
                repository=repository,
                sync=sync,
                sync_args=sync_args,
                tail=tail,
            ),
            env=self.base_env(env),
            cwd=cwd,
            timeout=timeout,
        )

    def calls(self) -> str:
        if not self.calls_path.is_file():
            return ""
        return self.calls_path.read_text(encoding="utf-8")

    def reset_calls(self) -> None:
        self.calls_path.write_text("", encoding="utf-8")


def test_successful_sync_opens_and_publishes_one_transaction(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run()
    assert result.returncode == 0, result.stderr
    assert fx.calls() == HISTORICAL_CALLS


def test_sync_without_a_timeout_stays_in_the_callers_process_group(tmp_path: Path) -> None:
    for phase in ("sync", "publish", "check"):
        fx = Fixture(tmp_path / phase)
        group = fx.root / "group"
        if phase == "sync":
            write_exec(fx.sync, SYNC_GROUP_SCRIPT)
            result = fx.run(env={"GROUP": os.fspath(group)})
        elif phase == "publish":
            result = fx.run(env={"STUB_PUBLISH_GROUP": os.fspath(group)})
        else:
            result = fx.run(extra=("--check",), env={"STUB_CHECK_GROUP": os.fspath(group)})
        assert result.returncode == 0, f"{phase} {result.stderr}"
        pid, process_group = group.read_text(encoding="utf-8").strip().split(" ", 1)
        assert pid != process_group, phase
        assert process_group == current_process_group(), phase
        assert result.stdout == "", phase
        assert result.stderr == "", phase
        if phase == "publish":
            assert fx.calls() == HISTORICAL_CALLS
        elif phase == "check":
            assert fx.calls() == (
                "list\n"
                "transaction repo.example\n"
                "sync --delete\n"
                "publish repo.example\n"
                "check repo.example\n"
            )


def test_successful_publish_writes_final_metrics_atomically_with_the_existing_mode(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    metrics.write_text("stale\n", encoding="utf-8")
    metrics.chmod(0o644)
    result = run_umask(
        fx.argv(metrics=metrics),
        fx.base_env({"STUB_TRANSACTION_DELAY": "0.1", "STUB_PUBLISH_DELAY": "0.1"}),
    )
    assert result.returncode == 0, result.stderr
    text = metrics.read_text(encoding="utf-8")
    assert "stale" not in text
    assert sample(text, "eb_cvmfs_last_result") == 1.0
    assert sample(text, "eb_cvmfs_exit_code") == 0.0
    assert sample(text, "eb_cvmfs_aborts") == 0.0
    published = sample(text, "eb_cvmfs_last_publish_timestamp_seconds")
    assert published is not None and published > 0.0, text
    duration = sample(text, "eb_cvmfs_last_transaction_duration_seconds")
    assert duration is not None and duration >= 0.2, text
    assert metrics.stat().st_mode & 0o777 == 0o644
    assert_no_tmp(fx.root)


def test_failed_sync_preserves_the_last_publish_and_records_its_completed_abort(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    first = fx.run(metrics=metrics)
    assert first.returncode == 0, first.stderr
    published = sample(
        metrics.read_text(encoding="utf-8"),
        "eb_cvmfs_last_publish_timestamp_seconds",
    )
    assert published is not None

    failed = fx.run(metrics=metrics, env={"SYNC_EXIT": "23", "STUB_ABORT_DELAY": "0.1"})
    assert failed.returncode == 23, failed.stderr
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 23.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") == published
    duration = sample(text, "eb_cvmfs_last_transaction_duration_seconds")
    assert duration is not None and duration >= 0.1, text


def test_signaled_sync_preserves_128_plus_signal_exit_code(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    write_exec(fx.sync, SYNC_SIGNAL_SCRIPT)
    result = fx.run(metrics=metrics)
    assert result.returncode == 143, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 143.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0


def test_an_abort_that_cannot_start_is_not_counted_or_called_complete(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(metrics=metrics, env={"SYNC_EXIT": "23", "REMOVE_SERVER": "1"})
    assert result.returncode == 23, result.stderr
    assert "cannot start cvmfs_server abort" in result.stderr
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_aborts") == 0.0
    assert sample(text, "eb_cvmfs_last_transaction_duration_seconds") is None


def test_a_metrics_write_failure_does_not_mask_the_sync_failure(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    metrics.mkdir()
    result = fx.run(metrics=metrics, env={"SYNC_EXIT": "23"})
    assert result.returncode == 23, result.stderr
    assert "cannot write metrics" in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )


def test_a_failed_publish_has_duration_but_no_success_timestamp(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(metrics=metrics, env={"STUB_PUBLISH_EXIT": "8"})
    assert result.returncode == 8, result.stderr
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 8.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") is None
    assert sample(text, "eb_cvmfs_last_transaction_duration_seconds") is not None


def test_a_shared_metrics_file_serializes_whole_invocations(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    release = fx.root / "sync.release"
    os.mkfifo(release, 0o600)
    ready = ReadyFifo(fx.root / "sync.ready.fifo")
    write_exec(fx.sync, SYNC_LOCK_SCRIPT)
    lock_path = fx.root / ".cvmfs.prom.lock"
    held = (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
    )
    first = popen_eb(
        fx.argv(metrics=metrics),
        fx.base_env(
            {
                "SYNC_READY_FIFO": os.fspath(ready.path),
                "SYNC_RELEASE": os.fspath(release),
            }
        ),
    )
    second: subprocess.Popen[str] | None = None
    try:
        wait_ready(ready, proc=first)
        assert first.poll() is None
        assert fx.calls() == held
        assert lock_path.is_file()
        second = popen_eb(fx.argv(metrics=metrics), fx.base_env())
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if second.poll() is not None:
                out, err = second.communicate(timeout=5)
                raise AssertionError(
                    f"second invocation finished before it opened the metrics lock: {err or out}"
                )
            if process_has_file_open(second.pid, lock_path):
                break
            time.sleep(0.01)
        else:
            raise AssertionError("second invocation did not open the metrics lock")
        assert second.poll() is None, (
            "second invocation finished while the first held the metrics lock"
        )
        calls_while_locked = fx.calls()
        write_fifo(release)
        assert calls_while_locked == held
        first_out, first_err = first.communicate(timeout=20)
        second_out, second_err = second.communicate(timeout=20)
        assert first.returncode == 0, first_err or first_out
        assert second.returncode == 0, second_err or second_out
        assert fx.calls() == HISTORICAL_CALLS * 2
    finally:
        ready.close()
        for proc in (second, first):
            if proc is not None:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
                if proc.stdout is not None:
                    proc.stdout.close()
                if proc.stderr is not None:
                    proc.stderr.close()


def test_successful_verification_runs_between_sync_and_publish_without_a_shell(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    verify = f"{fx.verify} --cache 'two words'"
    result = fx.run(verify=verify)
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify --cache two words\n"
        "publish repo.example\n"
    )
    assert result.stdout == "verify-stdout\n"
    assert result.stderr == "verify-stderr\n"


def test_failed_verification_is_aborted_and_preserves_its_output_and_status(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(verify=os.fspath(fx.verify), env={"VERIFY_EXIT": "29"})
    assert result.returncode == 29
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify \n"
        "abort -f repo.example\n"
    )
    assert result.stdout == "verify-stdout\n"
    assert result.stderr == "verify-stderr\n"


def test_failed_verification_preserves_last_publish_and_records_abort(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    first = fx.run(metrics=metrics)
    assert first.returncode == 0, first.stderr
    published = sample(
        metrics.read_text(encoding="utf-8"),
        "eb_cvmfs_last_publish_timestamp_seconds",
    )
    assert published is not None

    fx.reset_calls()
    failed = fx.run(
        metrics=metrics,
        verify=os.fspath(fx.verify),
        env={"VERIFY_EXIT": "29"},
    )
    assert failed.returncode == 29
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify \n"
        "abort -f repo.example\n"
    )
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 29.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") == published
    assert sample(text, "eb_cvmfs_last_transaction_duration_seconds") is not None


def test_verification_uses_a_shell_when_the_command_contains_shell_syntax(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(
        verify=SHELL_VERIFY,
        env={"PATH": f"{fx.bin}:{os.environ.get('PATH', '')}"},
    )
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify shell\n"
        "publish repo.example\n"
    )
    assert result.stdout == ""
    assert result.stderr == ""


def test_failed_sync_is_aborted_and_its_exit_status_is_returned(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(env={"SYNC_EXIT": "23", "STUB_ABORT_EXIT": "5"})
    assert result.returncode == 23
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )
    assert "abort failed" in result.stderr


def test_failed_sync_does_not_run_verification(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(verify=os.fspath(fx.verify), env={"SYNC_EXIT": "23"})
    assert result.returncode == 23
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )


def test_a_sync_timeout_kills_its_process_group_aborts_once_and_records_the_phase(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    child = fx.root / "child.identity"
    metrics = fx.root / "cvmfs.prom"
    write_exec(fx.sync, SYNC_TIMEOUT_SCRIPT)
    result = fx.run(
        metrics=metrics,
        extra=("--sync-timeout", "1"),
        env={"CHILD_IDENTITY": os.fspath(child)},
        timeout=20,
    )
    assert result.returncode == 124, result.stderr
    assert result.stdout == ""
    assert timeout_stderr("sync") in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )
    assert_descendant_dead(child)
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 124.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0
    assert 'eb_cvmfs_timeout{repository="repo.example",phase="sync"} 1' in text


def test_proc_stat_parser_handles_parenthesized_comm_and_zombies() -> None:
    live = "42 (my (sleep) child) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 777 0"
    zombie = "42 (sleep) Z 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 777 0"
    assert parse_proc_stat(live) == ("S", 777)
    assert parse_proc_stat(zombie) == ("Z", 777)
    self_stat = Path("/proc/self/stat").read_text(encoding="utf-8")
    parsed = parse_proc_stat(self_stat)
    assert parsed is not None
    state, start_time = parsed
    assert state != "Z"
    assert same_live_process(os.getpid(), start_time)
    assert not same_live_process(os.getpid(), start_time + 1)


def test_a_verification_timeout_aborts_without_retrying_or_publishing(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(
        metrics=metrics,
        verify=os.fspath(fx.verify),
        extra=("--verify-timeout", "1"),
        env={"VERIFY_DELAY": "30"},
        timeout=20,
    )
    assert result.returncode == 124, result.stderr
    assert result.stdout == "verify-stdout\n"
    assert "verification command timed out after 1 second" in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify \n"
        "abort -f repo.example\n"
    )
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_exit_code") == 124.0
    assert 'eb_cvmfs_timeout{repository="repo.example",phase="verify"} 1' in text


def test_a_verification_timeout_kills_its_process_group(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    child = fx.root / "verify-child.identity"
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(
        metrics=metrics,
        verify=os.fspath(fx.verify),
        extra=("--verify-timeout", "1"),
        env={"VERIFY_CHILD_IDENTITY": os.fspath(child)},
        timeout=20,
    )
    assert result.returncode == 124, result.stderr
    assert result.stdout == "verify-stdout\n"
    assert timeout_stderr("verification") in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify \n"
        "abort -f repo.example\n"
    )
    assert_descendant_dead(child)
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 124.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") is None
    assert 'eb_cvmfs_timeout{repository="repo.example",phase="verify"} 1' in text


def test_a_publish_timeout_kills_its_process_group_aborts_once_and_skips_check(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    child = fx.root / "publish-child.identity"
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(
        metrics=metrics,
        extra=("--publish-timeout", "1", "--check"),
        env={"STUB_PUBLISH_CHILD_IDENTITY": os.fspath(child)},
        timeout=20,
    )
    assert result.returncode == 124, result.stderr
    assert result.stdout == ""
    assert timeout_stderr("publish") in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish repo.example\n"
        "abort -f repo.example\n"
    )
    assert_descendant_dead(child)
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 124.0
    assert sample(text, "eb_cvmfs_aborts") == 1.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") is None
    assert 'eb_cvmfs_timeout{repository="repo.example",phase="publish"} 1' in text


def test_a_check_timeout_kills_its_process_group_without_aborting_the_publish(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    child = fx.root / "check-child.identity"
    metrics = fx.root / "cvmfs.prom"
    result = fx.run(
        metrics=metrics,
        extra=("--check", "--check-timeout", "1"),
        env={"STUB_CHECK_CHILD_IDENTITY": os.fspath(child)},
        timeout=20,
    )
    assert result.returncode == 124, result.stderr
    assert result.stdout == ""
    assert timeout_stderr("check") in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish repo.example\n"
        "check repo.example\n"
    )
    assert_descendant_dead(child)
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 0.0
    assert sample(text, "eb_cvmfs_exit_code") == 124.0
    assert sample(text, "eb_cvmfs_aborts") == 0.0
    published = sample(text, "eb_cvmfs_last_publish_timestamp_seconds")
    assert published is not None and published > 0.0, text
    assert 'eb_cvmfs_timeout{repository="repo.example",phase="check"} 1' in text


def test_an_existing_transaction_is_refused_before_sync(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(env={"STUB_IN_TRANSACTION": "1"})
    assert result.returncode == 2
    assert "already in a transaction" in result.stderr
    assert fx.calls() == "list\n"


def test_cvmfs_setup_and_publish_failures_stop_at_the_failing_command(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    listed = fx.run(env={"STUB_LIST_EXIT": "6"})
    assert listed.returncode == 2
    assert "cvmfs_server list failed" in listed.stderr
    assert fx.calls() == "list\n"

    fx.reset_calls()
    opened = fx.run(env={"STUB_TRANSACTION_EXIT": "7"})
    assert opened.returncode == 7
    assert fx.calls() == "list\ntransaction repo.example\n"

    fx.reset_calls()
    published = fx.run(env={"STUB_PUBLISH_EXIT": "8"})
    assert published.returncode == 8
    assert fx.calls() == HISTORICAL_CALLS


def test_a_sync_command_that_cannot_start_is_aborted_and_returns_127(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    missing = fx.root / "missing-sync"
    result = fx.run(sync=missing, sync_args=())
    assert result.returncode == 127
    assert "cannot start sync command" in result.stderr
    assert fx.calls() == "list\ntransaction repo.example\nabort -f repo.example\n"


def test_a_verification_command_that_cannot_start_is_aborted_and_returns_127(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    missing = fx.root / "missing-verify"
    result = fx.run(verify=os.fspath(missing))
    assert result.returncode == 127
    assert "cannot start verification command" in result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "abort -f repo.example\n"
    )


def test_a_missing_cvmfs_server_is_a_clear_error(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    empty = fx.root / "empty"
    empty.mkdir()
    result = fx.run(env={"PATH": os.fspath(empty)})
    assert result.returncode == 2
    assert "cannot start cvmfs_server list" in result.stderr
    assert fx.calls() == ""


def test_dry_run_prints_every_possible_command_without_running_one(tmp_path: Path) -> None:
    tag_args = ["--tag", "snapshot", "--tag-description", "two words", "--check"]
    for name in ("commands", "verify", "tags"):
        fx = Fixture(tmp_path / name)
        sync_line = f"{fx.sync} --delete"
        verify = f"{fx.verify} --cache 'two words'"
        if name == "commands":
            extra: list[str] = []
            expected = [
                "cvmfs_server list",
                "cvmfs_server transaction repo.example",
                sync_line,
                "cvmfs_server publish repo.example",
                "# on sync failure: cvmfs_server abort -f repo.example",
            ]
        elif name == "verify":
            extra = ["--verify-cmd", verify]
            expected = [
                "cvmfs_server list",
                "cvmfs_server transaction repo.example",
                sync_line,
                verify,
                "cvmfs_server publish repo.example",
                "# on sync or verification failure: cvmfs_server abort -f repo.example",
            ]
        else:
            extra = tag_args
            expected = [
                "cvmfs_server list",
                "cvmfs_server transaction repo.example",
                sync_line,
                "cvmfs_server publish -a snapshot -m 'two words' repo.example",
                "cvmfs_server check repo.example",
                "# on sync failure: cvmfs_server abort -f repo.example",
            ]
        result = eb(
            ["--dry-run", *extra, "repo.example", "--", os.fspath(fx.sync), "--delete"],
            env=fx.base_env(),
        )
        assert result.returncode == 0, f"{name} {result.stderr}"
        assert result.stdout == "".join(f"{line}\n" for line in expected), name
        assert result.stderr == "", name
        assert fx.calls() == "", name


def test_dry_run_renders_shell_verify_command_with_sh_c(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    cases = (
        ('test -s "$CACHE" && check', "sh -c 'test -s \"$CACHE\" && check'"),
        ("command -v check", "sh -c 'command -v check'"),
    )
    for verify_cmd, rendered in cases:
        result = eb(
            [
                "--dry-run",
                "--verify-cmd",
                verify_cmd,
                "repo.example",
                "--",
                os.fspath(fx.sync),
                "--delete",
            ],
            env=fx.base_env(),
        )
        assert result.returncode == 0, f"{verify_cmd}: {result.stderr}"
        assert result.stderr == ""
        assert result.stdout.splitlines() == [
            "cvmfs_server list",
            "cvmfs_server transaction repo.example",
            f"{fx.sync} --delete",
            rendered,
            "cvmfs_server publish repo.example",
            "# on sync or verification failure: cvmfs_server abort -f repo.example",
        ]
        assert fx.calls() == ""


def test_default_outputs_match_the_bytes_from_before_archive_manifests(tmp_path: Path) -> None:
    sync = "/opt/site/bin/sync-module-cache"
    empty = tmp_path / "empty"
    empty.mkdir()
    preview = eb(
        ["--dry-run", "repo.example", "--", sync, "--delete"],
        env={"PATH": os.fspath(empty)},
    )
    assert preview.returncode == 0
    assert preview.stdout == historical_dry_run(sync)
    assert preview.stderr == ""

    fx = Fixture(tmp_path / "plain")
    result = fx.run()
    assert result.returncode == 0, result.stderr
    assert result.stdout == ""
    assert result.stderr == ""
    assert fx.calls() == HISTORICAL_CALLS
    names = [entry.name for entry in fx.root.iterdir()]
    assert all(not name.endswith(".prom") and not name.endswith(".lock") for name in names), names

    measured = Fixture(tmp_path / "metrics")
    metrics = measured.root / "cvmfs.prom"
    written = measured.run(metrics=metrics)
    assert written.returncode == 0, written.stderr
    assert written.stdout == ""
    assert written.stderr == ""
    assert measured.calls() == HISTORICAL_CALLS
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 1.0
    assert sample(text, "eb_cvmfs_exit_code") == 0.0
    assert sample(text, "eb_cvmfs_aborts") == 0.0
    published = sample(text, "eb_cvmfs_last_publish_timestamp_seconds")
    assert published is not None and published > 0.0, text
    assert sample(text, "eb_cvmfs_last_transaction_duration_seconds") is not None
    assert (measured.root / ".cvmfs.prom.lock").is_file()


def test_absent_timeout_options_preserve_stdout_stderr_and_exit_status_bytes(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    result = fx.run()
    assert result.returncode == 0
    assert result.stdout == ""
    assert result.stderr == ""
    assert fx.calls() == HISTORICAL_CALLS

    sync = "/opt/site/bin/sync-module-cache"
    preview = eb(["--dry-run", "repo.example", "--", sync, "--delete"])
    assert preview.returncode == 0
    assert preview.stdout == historical_dry_run(sync)
    assert preview.stderr == ""


def test_archive_manifest_after_the_separator_stays_a_sync_argument(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(tail=("--archive-manifest", "ingest.json"))
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete --archive-manifest ingest.json\n"
        "publish repo.example\n"
    )
    assert "archive manifest" not in result.stderr


def test_a_refused_archive_does_not_open_a_transaction_or_change_dry_run_bytes(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    manifest = write_archive(fx.root, explicit_dir=False)
    result = fx.run(manifest=manifest)
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    assert "missing explicit directory `pkg`" in result.stderr
    assert fx.calls() == ""

    preview = eb(
        [
            "--dry-run",
            "--archive-manifest",
            os.fspath(manifest),
            "repo.example",
            "--",
            "/opt/site/bin/sync-module-cache",
            "--delete",
        ],
        env=fx.base_env(),
    )
    assert preview.returncode == 2, preview.stderr
    assert preview.stdout == ""
    assert fx.calls() == ""


def test_an_accepted_archive_keeps_the_historical_command_bytes(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    manifest = write_archive(fx.root, explicit_dir=True)
    result = fx.run(manifest=manifest)
    assert result.returncode == 0, result.stderr
    assert result.stdout == ""
    assert result.stderr == ""
    assert fx.calls() == HISTORICAL_CALLS

    sync = "/opt/site/bin/sync-module-cache"
    preview = eb(
        [
            "--dry-run",
            "--archive-manifest",
            os.fspath(manifest),
            "repo.example",
            "--",
            sync,
            "--delete",
        ],
        env=fx.base_env(),
    )
    assert preview.returncode == 0, preview.stderr
    assert preview.stdout == historical_dry_run(sync)
    assert preview.stderr == ""
    assert fx.calls() == HISTORICAL_CALLS


def test_an_accepted_archive_composes_with_verification_tags_and_check(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    manifest = write_archive(fx.root, explicit_dir=True)
    result = fx.run(
        manifest=manifest,
        verify=os.fspath(fx.verify),
        extra=("--tag", "snapshot", "--tag-description", "checked archive", "--check"),
    )
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "verify \n"
        "publish -a snapshot -m checked archive repo.example\n"
        "check repo.example\n"
    )


def test_gzip_archive_accepted_and_mismatched_sha256_refused(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    ingest = fx.root / "ingest"
    ingest.mkdir()
    buf = io.BytesIO()
    payload = b"hi\n"
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        dir_info = tarfile.TarInfo("pkg")
        dir_info.type = tarfile.DIRTYPE
        dir_info.mode = 0o755
        dir_info.uid = 0
        dir_info.gid = 0
        dir_info.mtime = 0
        tar.addfile(dir_info)
        file_info = tarfile.TarInfo("pkg/file")
        file_info.type = tarfile.REGTYPE
        file_info.mode = 0o644
        file_info.uid = 0
        file_info.gid = 0
        file_info.mtime = 0
        file_info.size = len(payload)
        tar.addfile(file_info, io.BytesIO(payload))
    (ingest / "cache.tar.gz").write_bytes(gzip.compress(buf.getvalue(), mtime=0))
    manifest = manifest_for(fx.root, "cache.tar.gz", "i32")

    accepted = fx.run(manifest=manifest)
    assert accepted.returncode == 0, accepted.stderr
    assert accepted.stdout == ""
    assert accepted.stderr == ""
    assert fx.calls() == HISTORICAL_CALLS

    fx.reset_calls()
    bad_manifest = fx.root / "bad-sha.json"
    bad_manifest.write_text(
        "{\n"
        '  "directory": "ingest",\n'
        '  "name": "cache.tar.gz",\n'
        f'  "sha256": "{"0" * 64}",\n'
        '  "uid_type": "i32",\n'
        '  "gid_type": "i32"\n'
        "}\n",
        encoding="utf-8",
    )
    refused = fx.run(manifest=bad_manifest)
    assert refused.returncode == 2, refused.stderr
    assert refused.stdout == ""
    assert "archive sha256 does not match the manifest" in refused.stderr
    assert fx.calls() == ""


def test_dry_run_updates_only_invocation_metrics(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "cvmfs.prom"
    result = eb(
        ["--dry-run", "--metrics-file", os.fspath(metrics), "repo.example", "--", os.fspath(fx.sync)],
        env=fx.base_env(),
    )
    assert result.returncode == 0, result.stderr
    assert result.stderr == ""
    assert "cvmfs_server list" in result.stdout
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 1.0
    assert sample(text, "eb_cvmfs_exit_code") == 0.0
    assert sample(text, "eb_cvmfs_aborts") == 0.0
    assert sample(text, "eb_cvmfs_last_publish_timestamp_seconds") is None
    assert sample(text, "eb_cvmfs_last_transaction_duration_seconds") is None
    assert fx.calls() == ""


def test_dry_run_metrics_update_does_not_block_on_fifo(tmp_path: Path) -> None:
    metrics = tmp_path / "metrics.prom"
    os.mkfifo(metrics, 0o600)
    result = eb(
        [
            "--dry-run",
            "--metrics-file",
            os.fspath(metrics),
            "repo.example.org",
            "--",
            "true",
        ],
        timeout=5,
    )
    assert result.returncode == 0, result.stderr
    assert "cvmfs_server list" in result.stdout
    assert stat.S_ISREG(metrics.lstat().st_mode)
    text = metrics.read_text(encoding="utf-8")
    assert sample(text, "eb_cvmfs_last_result") == 1.0
    assert sample(text, "eb_cvmfs_exit_code") == 0.0


def test_metrics_directory_cannot_be_replaced(tmp_path: Path) -> None:
    metrics = tmp_path / "bad-dir.prom"
    metrics.mkdir()
    result = eb(
        [
            "--dry-run",
            "--metrics-file",
            os.fspath(metrics),
            "repo.example.org",
            "--",
            "true",
        ],
        timeout=5,
    )
    assert result.returncode == 1, result.stderr
    assert "cannot write metrics" in result.stderr


def test_metrics_symlink_is_refused(tmp_path: Path) -> None:
    target = tmp_path / "target.prom"
    target.write_text("keep\n", encoding="utf-8")
    link = tmp_path / "link.prom"
    link.symlink_to(target)
    result = eb(
        [
            "--dry-run",
            "--metrics-file",
            os.fspath(link),
            "repo.example.org",
            "--",
            "true",
        ],
        timeout=5,
    )
    assert result.returncode == 1, result.stderr
    assert "cannot write metrics" in result.stderr
    assert "symbolic link" in result.stderr
    assert target.read_text(encoding="utf-8") == "keep\n"


@pytest.mark.parametrize("bad_kind", ["fifo", "dir"])
def test_non_regular_archive_manifest_is_refused_promptly(
    tmp_path: Path,
    bad_kind: str,
) -> None:
    manifest = tmp_path / f"bad-{bad_kind}.json"
    if bad_kind == "fifo":
        os.mkfifo(manifest, 0o600)
    else:
        manifest.mkdir()
    result = eb(
        [
            "--dry-run",
            "--archive-manifest",
            os.fspath(manifest),
            "repo.example",
            "--",
            "true",
        ],
        timeout=5,
    )
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    assert "cannot read manifest" in result.stderr


def test_publish_passes_named_tag_and_description_to_cvmfs_server(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(
        extra=("--tag", "release-2026-03", "--tag-description", "module cache refresh"),
    )
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish -a release-2026-03 -m module cache refresh repo.example\n"
    )


def test_publish_accepts_tag_without_description_and_equals_form(tmp_path: Path) -> None:
    fx = Fixture(tmp_path / "tag-only")
    tag_only = fx.run(extra=("--tag", "release-2026-03"))
    assert tag_only.returncode == 0, tag_only.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish -a release-2026-03 repo.example\n"
    )

    fx_eq = Fixture(tmp_path / "tag-equals")
    equals = fx_eq.run(
        extra=("--tag=release-2026-04", "--tag-description=module cache refresh"),
    )
    assert equals.returncode == 0, equals.stderr
    assert fx_eq.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish -a release-2026-04 -m module cache refresh repo.example\n"
    )


def test_publish_check_runs_after_a_successful_publish(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(extra=("--check",))
    assert result.returncode == 0, result.stderr
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish repo.example\n"
        "check repo.example\n"
    )


def test_a_failed_publish_does_not_run_check(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(extra=("--check",), env={"STUB_PUBLISH_EXIT": "8"})
    assert result.returncode == 8
    assert fx.calls() == HISTORICAL_CALLS


def test_check_failure_returns_its_status_after_publish(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    result = fx.run(extra=("--check",), env={"STUB_CHECK_EXIT": "11"})
    assert result.returncode == 11
    assert fx.calls() == (
        "list\n"
        "transaction repo.example\n"
        "sync --delete\n"
        "publish repo.example\n"
        "check repo.example\n"
    )


USAGE_ERRORS: list[object] = [
    pytest.param([], id="no-args"),
    pytest.param(["repo.example"], id="repo-only"),
    pytest.param(["repo.example", "--"], id="missing-sync-after-separator"),
    pytest.param(["repo.example", "sync"], id="missing-separator"),
    pytest.param(["--metrics-file"], id="metrics-missing-path"),
    pytest.param(["--metrics-file=", "repo.example", "--", "sync"], id="metrics-empty"),
    pytest.param(
        ["--metrics-file", "a", "--metrics-file=b", "repo.example", "--", "sync"],
        id="metrics-twice",
    ),
    pytest.param(["--unknown", "repo.example", "--", "sync"], id="unknown"),
    pytest.param(["--verify-cmd"], id="verify-missing"),
    pytest.param(["--verify-cmd", "", "repo.example", "--", "sync"], id="verify-empty"),
    pytest.param(["--sync-timeout"], id="sync-timeout-missing"),
    pytest.param(["--sync-timeout", "0", "repo.example", "--", "sync"], id="sync-timeout-zero"),
    pytest.param(["--sync-timeout", "1.5", "repo.example", "--", "sync"], id="sync-timeout-fraction"),
    pytest.param(
        ["--sync-timeout", "2147483648", "repo.example", "--", "sync"],
        id="sync-timeout-i32",
    ),
    pytest.param(
        ["--sync-timeout", "18446744073709551615", "repo.example", "--", "sync"],
        id="sync-timeout-u64",
    ),
    pytest.param(
        ["--sync-timeout", "1", "--sync-timeout=2", "repo.example", "--", "sync"],
        id="sync-timeout-twice",
    ),
    pytest.param(["--publish-timeout"], id="publish-timeout-missing"),
    pytest.param(["--publish-timeout=0", "repo.example", "--", "sync"], id="publish-timeout-zero"),
    pytest.param(
        ["--publish-timeout", "1", "--publish-timeout=2", "repo.example", "--", "sync"],
        id="publish-timeout-twice",
    ),
    pytest.param(
        ["--check-timeout", "1", "repo.example", "--", "sync"],
        id="check-timeout-without-check",
    ),
    pytest.param(
        ["--check", "--check-timeout=0", "repo.example", "--", "sync"],
        id="check-timeout-zero",
    ),
    pytest.param(
        ["--check", "--check-timeout", "1", "--check-timeout=2", "repo.example", "--", "sync"],
        id="check-timeout-twice",
    ),
    pytest.param(
        ["--verify-timeout", "1", "repo.example", "--", "sync"],
        id="verify-timeout-without-cmd",
    ),
    pytest.param(
        ["--verify-cmd", "verify", "--verify-timeout=0", "repo.example", "--", "sync"],
        id="verify-timeout-zero",
    ),
    pytest.param(
        ["--verify-cmd", "verify", "--verify-cmd", "again", "repo.example", "--", "sync"],
        id="verify-twice",
    ),
    pytest.param(
        ["--verify-cmd", "unterminated '", "repo.example", "--", "sync"],
        id="verify-unterminated",
    ),
    pytest.param(["--tag", "repo.example", "--", "sync"], id="tag-missing-name"),
    pytest.param(["--tag", "", "repo.example", "--", "sync"], id="tag-empty"),
    pytest.param(["--tag", "a", "--tag", "b", "repo.example", "--", "sync"], id="tag-twice"),
    pytest.param(
        ["--tag-description", "note", "repo.example", "--", "sync"],
        id="description-without-tag",
    ),
    pytest.param(
        ["--tag-description", "", "--tag", "a", "repo.example", "--", "sync"],
        id="description-empty",
    ),
]


@pytest.mark.parametrize("args", USAGE_ERRORS)
def test_invalid_arguments_are_usage_errors(tmp_path: Path, args: list[str]) -> None:
    result = eb(args, cwd=tmp_path)
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    assert result.stderr.startswith("eb-cvmfs:")


def test_concurrent_fixture_exec_writes_do_not_hit_text_file_busy(tmp_path: Path) -> None:
    errors: list[BaseException] = []

    def worker(index: int) -> None:
        try:
            for turn in range(2):
                fx = Fixture(tmp_path / f"w{index}-{turn}")
                result = fx.run()
                assert result.returncode == 0, result.stderr
        except BaseException as exc:  # noqa: BLE001 - collected for joining thread
            errors.append(exc)

    threads = [threading.Thread(target=worker, args=(index,)) for index in range(2)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert errors == []


def test_archive_manifest_accepts_equals_form_and_rejects_empty_or_duplicate(
    tmp_path: Path,
) -> None:
    fx = Fixture(tmp_path)
    manifest = write_archive(fx.root, explicit_dir=True)
    accepted = eb(
        [f"--archive-manifest={manifest}", "--dry-run", "repo.example", "--", os.fspath(fx.sync)],
        env=fx.base_env(),
    )
    assert accepted.returncode == 0, accepted.stderr
    assert accepted.stderr == ""
    assert "cvmfs_server list" in accepted.stdout
    assert fx.calls() == ""

    empty = eb(
        ["--archive-manifest=", "--dry-run", "repo.example", "--", os.fspath(fx.sync)],
        env=fx.base_env(),
    )
    assert empty.returncode == 2
    assert "`--archive-manifest` needs a path" in empty.stderr
    assert empty.stdout == ""
    assert fx.calls() == ""

    separator = eb(
        ["--archive-manifest=--", "--dry-run", "repo.example", "--", os.fspath(fx.sync)],
        env=fx.base_env(),
    )
    assert separator.returncode == 2
    assert "`--archive-manifest` needs a path" in separator.stderr
    assert separator.stdout == ""
    assert fx.calls() == ""

    duplicate = eb(
        [
            f"--archive-manifest={manifest}",
            "--archive-manifest",
            "other.json",
            "repo.example",
            "--",
            os.fspath(fx.sync),
        ],
        env=fx.base_env(),
    )
    assert duplicate.returncode == 2
    assert "`--archive-manifest` was given twice" in duplicate.stderr
    assert duplicate.stdout == ""
    assert fx.calls() == ""


def test_metrics_file_equals_separator_is_a_usage_error(tmp_path: Path) -> None:
    result = eb(
        ["--dry-run", "--metrics-file=--", "repo.example", "--", "sync"],
        cwd=tmp_path,
    )
    assert result.returncode == 2, result.stderr
    assert "--metrics-file requires PATH" in result.stderr
    assert result.stdout == ""
    assert not (tmp_path / "--").exists()


def test_metrics_file_prep_failure_is_a_usage_error(tmp_path: Path) -> None:
    fx = Fixture(tmp_path)
    metrics = fx.root / "missing" / "cvmfs.prom"
    result = fx.run(metrics=metrics)
    assert result.returncode == 2, result.stderr
    assert "cannot prepare metrics" in result.stderr
    assert result.stdout == ""
    assert fx.calls() == ""
    assert not metrics.exists()


@pytest.mark.parametrize(
    ("argv", "message"),
    [
        pytest.param(("--metrics-file", "--check"), "--metrics-file requires PATH", id="metrics-file"),
        pytest.param(("--tag", "--check"), "`--tag` requires NAME", id="tag"),
        pytest.param(
            ("--tag", "release", "--tag-description", "--check"),
            "`--tag-description` requires TEXT",
            id="tag-description",
        ),
        pytest.param(("--verify-cmd", "--check"), "`--verify-cmd` requires CMD", id="verify-cmd"),
        pytest.param(
            ("--archive-manifest", "--check"),
            "`--archive-manifest` needs a path",
            id="archive-manifest",
        ),
        pytest.param(("--sync-timeout", "--check"), "`--sync-timeout` requires SEC", id="sync-timeout"),
        pytest.param(
            ("--verify-timeout", "--check"),
            "`--verify-timeout` requires SEC",
            id="verify-timeout",
        ),
        pytest.param(
            ("--publish-timeout", "--check"),
            "`--publish-timeout` requires SEC",
            id="publish-timeout",
        ),
        pytest.param(
            ("--check-timeout", "--check"),
            "`--check-timeout` requires SEC",
            id="check-timeout",
        ),
    ],
)
def test_value_options_do_not_consume_the_next_long_option(
    tmp_path: Path,
    argv: tuple[str, ...],
    message: str,
) -> None:
    result = eb(
        ["--dry-run", *argv, "repo.example", "--", os.fspath(tmp_path / "sync")],
        cwd=tmp_path,
    )
    assert result.returncode == 2, result.stderr
    assert result.stdout == ""
    assert result.stderr == f"eb-cvmfs: {message}\n"
    assert not (tmp_path / "--check").exists()


def _diagnostic_invocation(
    kind: str,
    fx: Fixture,
) -> tuple[list[str], dict[str, str] | None, float]:
    if kind == "unknown":
        return ["--no-such-option"], None, 30.0
    if kind == "metrics-prep":
        return fx.argv(metrics=fx.root / "missing" / "cvmfs.prom"), fx.base_env(), 30.0
    if kind == "missing-server":
        empty = fx.root / "empty"
        empty.mkdir()
        return fx.argv(), fx.base_env({"PATH": os.fspath(empty)}), 30.0
    if kind == "metrics-write":
        metrics = fx.root / "cvmfs.prom"
        metrics.mkdir()
        return fx.argv(metrics=metrics), fx.base_env({"SYNC_EXIT": "23"}), 30.0
    if kind == "missing-sync":
        return fx.argv(sync=fx.root / "missing-sync", sync_args=()), fx.base_env(), 30.0
    if kind == "missing-verify":
        return fx.argv(verify=os.fspath(fx.root / "missing-verify")), fx.base_env(), 30.0
    if kind == "sync-timeout":
        return (
            fx.argv(extra=("--sync-timeout", "1")),
            fx.base_env({"SYNC_DELAY": "30"}),
            20.0,
        )
    if kind == "abort-fails":
        return fx.argv(), fx.base_env({"SYNC_EXIT": "23", "STUB_ABORT_EXIT": "5"}), 30.0
    if kind == "abort-missing":
        return fx.argv(), fx.base_env({"SYNC_EXIT": "23", "REMOVE_SERVER": "1"}), 30.0
    raise AssertionError(kind)


DIAGNOSTICS = (
    ("an unknown option", 2, "unknown"),
    ("metrics that cannot be prepared", 2, "metrics-prep"),
    ("a missing cvmfs_server", 2, "missing-server"),
    ("metrics that cannot be written", 23, "metrics-write"),
    ("a sync command that cannot start", 127, "missing-sync"),
    ("a verification command that cannot start", 127, "missing-verify"),
    ("a sync timeout", 124, "sync-timeout"),
    ("an abort that fails", 23, "abort-fails"),
    ("an abort that cannot start", 23, "abort-missing"),
)


def test_diagnostics_keep_the_exit_status_when_stderr_is_unwritable(tmp_path: Path) -> None:
    failures: list[str] = []
    for index, (name, expected, kind) in enumerate(DIAGNOSTICS):
        fx = Fixture(tmp_path / f"{index}-normal")
        args, env, timeout = _diagnostic_invocation(kind, fx)
        normal = eb(args, env=env, timeout=timeout)
        if normal.returncode != expected or normal.stderr == "":
            failures.append(
                f"{name}: exited {normal.returncode} with stderr {normal.stderr!r}, "
                f"expected {expected} and a diagnostic"
            )
            continue
        for fault in ("full", "pipe"):
            faulted_fx = Fixture(tmp_path / f"{index}-{fault}")
            fault_args, fault_env, fault_timeout = _diagnostic_invocation(kind, faulted_fx)
            with write_fd(fault) as fd:
                faulted = run_bin_bytes(
                    "eb-cvmfs",
                    fault_args,
                    env=fault_env,
                    stdout=subprocess.PIPE,
                    stderr=fd,
                    timeout=fault_timeout,
                )
            if faulted.returncode != expected:
                failures.append(
                    f"{name} with stderr {fault}: exited {faulted.returncode}, expected {expected}"
                )
    assert failures == [], "an unwritable stderr changed an exit status:\n" + "\n".join(failures)


def test_help_and_version() -> None:
    help_text = _help_text()
    version_line = f"eb-cvmfs {_package_version()}\n"
    for flag in ("--help", "-h"):
        result = eb([flag])
        assert result.returncode == 0, result.stderr
        assert result.stdout == help_text
        assert result.stderr == ""
    for flag in ("--version", "-V"):
        result = eb([flag])
        assert result.returncode == 0, result.stderr
        assert result.stdout == version_line
        assert result.stderr == ""


def test_closed_stdout_is_success() -> None:
    invocations = (
        ["--help"],
        ["-h"],
        ["--version"],
        ["-V"],
        ["--dry-run", "repo.example", "--", "sync"],
    )
    for args in invocations:
        with write_fd("pipe") as fd:
            result = run_bin_bytes("eb-cvmfs", args, stdout=fd, stderr=subprocess.PIPE)
        assert result.returncode == 0, f"{args}: {text_of(result.stderr)}"


def test_full_stdout_names_the_write_error() -> None:
    invocations = (
        ["--dry-run", "repo.example", "--", "true"],
        ["--help"],
        ["--version"],
    )
    seen: str | None = None
    for args in invocations:
        with write_fd("full") as fd:
            result = run_bin_bytes("eb-cvmfs", args, stdout=fd, stderr=subprocess.PIPE)
        stderr = text_of(result.stderr)
        assert result.returncode == 2, f"{args}: {stderr}"
        observed = canonical_stdout_error(stderr)
        assert observed is not None, stderr
        if seen is None:
            seen = observed
        else:
            assert observed == seen, f"{args} used {observed}, expected {seen}"


def test_unwritable_stdout_and_stderr_preserve_exit_code() -> None:
    invocations = (
        ["--dry-run", "repo.example", "--", "true"],
        ["--help"],
        ["--version"],
    )
    for args in invocations:
        for fault in ("full", "pipe"):
            with write_fd("full") as out_fd, write_fd(fault) as err_fd:
                result = run_bin_bytes("eb-cvmfs", args, stdout=out_fd, stderr=err_fd)
            assert result.returncode == 2, (
                f"{args} with full stdout and {fault} stderr exited {result.returncode}"
            )


def test_usage_error_preserves_exit_code_with_unwritable_stderr() -> None:
    for fault in ("full", "pipe"):
        with write_fd(fault) as err_fd:
            result = run_bin_bytes(
                "eb-cvmfs",
                ["--no-such-option"],
                stdout=subprocess.DEVNULL,
                stderr=err_fd,
            )
        assert result.returncode == 2, (
            f"--no-such-option with {fault} stderr exited {result.returncode}"
        )


def test_non_utf8_archive_manifest_path_is_handled(tmp_path: Path) -> None:
    for args in (
        [b"--archive-manifest", b"bad-\x80.json", b"repo.example", b"--", b"/bin/true"],
        [b"--archive-manifest=bad-\x80.json", b"repo.example", b"--", b"/bin/true"],
    ):
        result = run_bin_bytes("eb-cvmfs", args, cwd=tmp_path)
        stderr = text_of(result.stderr)
        assert result.returncode == 2, f"{args!r}: {stderr}"
        assert "eb-cvmfs:" in stderr, f"{args!r}: {stderr}"
        assert "panicked at" not in stderr, f"{args!r}: {stderr}"
        assert result.stdout == b"", f"{args!r}: {stderr}"


def test_non_utf8_metrics_file_and_positional_are_handled_without_panic(tmp_path: Path) -> None:
    for args in (
        [b"--metrics-file", b"missing-\x80/cvmfs.prom", b"repo.example", b"--", b"/bin/true"],
        [b"--metrics-file=missing-\x80/cvmfs.prom", b"repo.example", b"--", b"/bin/true"],
    ):
        metrics_res = run_bin_bytes("eb-cvmfs", args, cwd=tmp_path)
        metrics_err = text_of(metrics_res.stderr)
        assert metrics_res.returncode == 2, f"{args!r}: {metrics_err}"
        assert "eb-cvmfs:" in metrics_err, f"{args!r}: {metrics_err}"
        assert "panicked at" not in metrics_err, f"{args!r}: {metrics_err}"
        assert metrics_res.stdout == b"", f"{args!r}: {metrics_err}"

    repo_res = run_bin_bytes(
        "eb-cvmfs",
        [b"repo-\x80.example", b"--", b"/bin/true"],
        cwd=tmp_path,
    )
    repo_err = text_of(repo_res.stderr)
    assert repo_res.returncode == 2, repo_err
    assert "eb-cvmfs:" in repo_err
    assert "not valid UTF-8" in repo_err
    assert "panicked at" not in repo_err
    assert repo_res.stdout == b""

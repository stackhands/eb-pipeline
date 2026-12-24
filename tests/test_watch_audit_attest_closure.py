"""Black-box tests for watch, audit, attest/verify, closure, and generated CLI assets.

Each test drives the Zig ``eb-pipeline`` binary the way the Rust parity oracle
does: stub ``eb`` / ``eb-stack`` / ``rfc9162-sidecar`` / ``eb-local``, then
assert exit codes, stdout, stderr, and the files those commands leave behind.
"""

from __future__ import annotations

import base64
import errno
import hashlib
import json
import os
import signal
import stat
import subprocess
import threading
import time
from pathlib import Path
from typing import Mapping

import pytest

from helpers import (
    REPO_ROOT,
    STAMP,
    LockHolder,
    ReadyFifo,
    SiteFixture,
    bin_path,
    clean_env,
    eessi_vars,
    run_bin,
    set_revision,
    write_exec,
)

FIXTURES = REPO_ROOT / "tests" / "fixtures"
LATER = "20260102_000000"
WATCH = '[watch]\neasyconfigs = ["@ROOT@/robot"]\n'
WATCH_BARE = "[watch]\n"
CMAKE = "CMake-3.27.6-GCCcore-13.2.0.eb"
LIBEVENT = "libevent-2.1.12-GCCcore-13.2.0.eb"
UNZIP = "UnZip-6.0-GCCcore-13.2.0.eb"
LIST = (
    "Foo-1.0-GCCcore-13.2.0.eb\n"
    "Bar-2.0-GCCcore-13.2.0.eb\n"
    "Baz-3.0-GCCcore-13.2.0.eb --try-amend='configopts=-DX=OFF -DY=OFF' --rebuild\n"
    "Qux-4.0-GCCcore-13.2.0.eb\n"
)
BAZ_REBUILD = "Baz-3.0-GCCcore-13.2.0.eb '--try-amend=configopts=-DX=OFF -DY=OFF' --rebuild"
PLAN = """\
EESSI 2023.06 x86_64/generic: 4 recorded installs, 3 to rebuild, 1 kept, 0 unaffected, 0 gone
rebuild, in this order:
   1. Foo/1.0-GCCcore-13.2.0    CMake/3.27.6-GCCcore-13.2.0 changed (review, builddependency); libevent/2.1.12-GCCcore-13.2.0 changed (no-rebuild, runtime)
   2. Qux/4.0-GCCcore-13.2.0    Foo/1.0-GCCcore-13.2.0 rebuilt (review, builddependency)
   3. UnZip/6.0-GCCcore-13.2.0  not installed: a dependency eb-stack plans for the rebuild
   4. Baz/3.0-GCCcore-13.2.0    UnZip/6.0-GCCcore-13.2.0 vanished (no-rebuild, runtime)
kept:
      Bar/2.0-GCCcore-13.2.0    libevent/2.1.12-GCCcore-13.2.0 changed (no-rebuild, runtime)
"""
UNAFFECTED = """\
EESSI 2023.06 x86_64/generic: 4 recorded installs, 0 to rebuild, 0 kept, 4 unaffected, 0 gone
unaffected:
      Bar/2.0-GCCcore-13.2.0
      Baz/3.0-GCCcore-13.2.0
      Foo/1.0-GCCcore-13.2.0
      Qux/4.0-GCCcore-13.2.0
"""
NO_STACK_STDOUT = """\
EESSI 2023.06 x86_64/generic: 4 recorded installs, 1 to rebuild, 0 kept, 3 unaffected, 0 gone
rebuild, in an order not known without eb-stack:
      Foo/1.0-GCCcore-13.2.0  CMake/3.27.6-GCCcore-13.2.0 changed (review, builddependency)
unaffected:
      Bar/2.0-GCCcore-13.2.0
      Baz/3.0-GCCcore-13.2.0
      Qux/4.0-GCCcore-13.2.0
"""
SRUN = r"""#!/bin/sh
if [ -n "${STUB_SRUN_REFUSE:-}" ]; then
  echo "srun: error: Unable to allocate resources: Invalid account or account/partition combination specified" >&2
  exit 1
fi
while [ $# -gt 0 ]; do case $1 in -*) shift ;; *) break ;; esac; done
SLURM_JOB_ID=4242 SLURM_JOB_USER=alice exec "$@"
"""
EB_STACK_AUDIT = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-stack 0.7.4"; exit 0;; esac
[ -n "${STUB_AUDIT_SIGNAL:-}" ] && kill "-$STUB_AUDIT_SIGNAL" "$$"
echo "$*" >> "$D/ebstack.calls"
cmd="$1"; shift
if [ "$cmd" = stack ]; then cmd="stack-$1"; shift; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) out="$2"; shift;;
    --out) outfile="$2"; shift;;
    --backport-list) backport="$2"; shift;;
  esac
  shift
done
backport_count="${STUB_BACKPORT:-0}"
case "$cmd" in
  rebuild-set)
    mkdir -p "$out/rebuilds"
    printf 'easyconfigs:\n  - Foo-1.0-GCCcore-13.2.0.eb\n' > "$out/rebuilds/CVE-2026-0001.yml"
    if [ -n "${STUB_AUDIT_TRUNCATED_REBUILD_SET:-}" ]; then
      printf '{' > "$out/rebuild-set.json"
    else
      printf '{"schema_version":5,"rows":[]}\n' > "$out/rebuild-set.json"
    fi
    echo "changed=1 rows=1 must-rebuild=1 review=0 no-rebuild=0 missing=0 easystacks=1 skipped_easyconfigs=0 findings_modules=1 backport=$backport_count out=$out"
    ;;
  stack-sbom)
    if [ -n "${STUB_AUDIT_TRUNCATED_SBOM:-}" ]; then
      printf '{' > "$outfile"
    else
      printf '%s\n' '{"bomFormat":"CycloneDX","specVersion":"1.5"}' > "$outfile"
    fi
    : > "$backport"
    echo "sbom=$outfile components=1 recipes_read=1 recipes_unreadable=0 with_artifact_facts=0"
    echo "backport=$backport_count recorded=1 stack=1 out=$backport"
    ;;
  component-reach)
    mkdir -p "$out"
    if [ -n "${STUB_AUDIT_TRUNCATED_COMPONENT:-}" ]; then
      printf '{' > "$out/component-reach.json"
    else
      printf '{"kind":"ok"}\n' > "$out/component-reach.json"
    fi
    echo "cve=CVE-2026-0001 packages=1 generation=2026.06 carriers=1 changed=1 must-rebuild=1 review=0 no-rebuild=0 out=$out"
    ;;
esac
exit 0
"""
ATTEST_EB_STACK = r"""#!/bin/sh
printf '%s\n' "$*" >> "$STUB_DIR/ebstack.calls"
case "$1" in
  --version) echo "eb-stack 0.7.4"; exit 0 ;;
esac
if [ "$1" = stack ] && [ "$2" = order ]; then
  out=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) out=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s\n' "$STUB_EASYCONFIG" > "$out"
  exit 0
fi
if [ "$1" = recipe ] && [ "$2" = easyblock ]; then
  printf '%s\n' "${STUB_EASYBLOCK_CLASS:-ConfigureMake}"
  exit 0
fi
exit 0
"""
SIDECAR = r"""#!/bin/sh
printf '%s\n' "$*" >> "$STUB_DIR/sidecar.calls"
cmd=$1
shift
dir="" path="" proof="" blob=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) dir=$2; shift 2 ;;
    --path) path=$2; shift 2 ;;
    --proof) proof=$2; shift 2 ;;
    --blob-file) blob=$2; shift 2 ;;
    --key|--origin|--trusted) shift 2 ;;
    *) shift ;;
  esac
done
case "$cmd" in
  init|sync|snapshot) exit 0 ;;
  prove)
    hash=$(sha256sum "$dir/$path" | awk '{print $1}')
    entry=$(printf '{"blob":"%s","op":"put","path":"%s"}' "$hash" "$path")
    root=$(printf '\000%s' "$entry" | sha256sum | awk '{print $1}')
    printf '{"blob":"%s","checkpoint":"note","entry":"%s","inclusion":[],"index":0,"op":"put","origin":"example.org/inputs","path":"%s","root":"%s","size":1}\n' "$hash" "$(printf '%s' "$entry" | sed 's/"/\\"/g')" "$path" "$root"
    exit 0 ;;
  verify-proof)
    if grep -q '"op": "tampered"' "$proof"; then
      echo "proof rejected" >&2
      exit 1
    fi
    want=$(sed -n 's/.*"blob": *"\([0-9a-f]*\)".*/\1/p' "$proof" | head -1)
    got=$(sha256sum "$blob" | awk '{print $1}')
    if [ "$want" != "$got" ]; then
      echo "blob file sha256 $got does not match blob $want" >&2
      exit 1
    fi
    echo "verified proof inputs index 0 size 1 root $want by 1 trusted key(s)"
    exit 0 ;;
esac
echo "unknown $cmd" >&2
exit 2
"""
FINDINGS_CSV = (
    "severity,vuln_id,package,used_in\n"
    "high,CVE-2026-0001,zlib,Foo/1.0-GCCcore-13.2.0\n"
)


def expect(result: subprocess.CompletedProcess[str], code: int) -> subprocess.CompletedProcess[str]:
    assert result.returncode == code, (
        f"exit {result.returncode}, expected {code}\n"
        f"--- stdout ---\n{result.stdout}\n--- stderr ---\n{result.stderr}"
    )
    return result


def pipeline_env(t: SiteFixture, extra: Mapping[str, str] | None = None) -> dict[str, str]:
    merged: dict[str, str | None] = {
        "PATH": f"{t.stubs}:{os.environ.get('PATH', '')}",
        "STUB_DIR": str(t.root),
        "EB_PIPELINE_LOG_STAMP": None,
        "EB_PIPELINE_RUN_ID": None,
    }
    if extra:
        merged.update(extra)
    return clean_env(merged, strip_eessi=True, strip_pipeline_vars=False)


def stack(t: SiteFixture) -> None:
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    t.eessi_module("libevent", "2.1.12-GCCcore-13.2.0")
    t.eessi_module("UnZip", "6.0-GCCcore-13.2.0")
    t.deps(
        [
            ("Foo/1.0-GCCcore-13.2.0", CMAKE, "review", "builddependency"),
            ("Foo/1.0-GCCcore-13.2.0", LIBEVENT, "no-rebuild", "runtime"),
            ("Bar/2.0-GCCcore-13.2.0", LIBEVENT, "no-rebuild", "runtime"),
            ("Baz/3.0-GCCcore-13.2.0", UNZIP, "no-rebuild", "runtime"),
            ("Qux/4.0-GCCcore-13.2.0", "Foo-1.0-GCCcore-13.2.0.eb", "review", "builddependency"),
        ]
    )
    (t.root / "order.txt").write_text(
        "Foo-1.0-GCCcore-13.2.0.eb\nQux-4.0-GCCcore-13.2.0.eb\nBaz-3.0-GCCcore-13.2.0.eb\n",
        encoding="utf-8",
    )
    (t.root / "robot").mkdir(parents=True, exist_ok=True)


def record_deps(t: SiteFixture) -> None:
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    t.eessi_module("libevent", "2.1.12-GCCcore-13.2.0")
    t.deps(
        [
            ("Foo/1.0-GCCcore-13.2.0", CMAKE, "review", "builddependency"),
            ("Foo/1.0-GCCcore-13.2.0", LIBEVENT, "no-rebuild", "runtime"),
            ("Bar/2.0-GCCcore-13.2.0", LIBEVENT, "no-rebuild", "runtime"),
            ("libevent/2.1.12-GCCcore-13.2.0", LIBEVENT, "must-rebuild", "changed"),
        ]
    )


def change(t: SiteFixture) -> None:
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    t.eessi_module("libevent", "2.1.12-GCCcore-13.2.0")
    t.remove_eessi_module("UnZip", "6.0-GCCcore-13.2.0")
    (t.root / "missing.txt").write_text(
        "Baz-3.0-GCCcore-13.2.0.eb UnZip/6.0-GCCcore-13.2.0\n",
        encoding="utf-8",
    )


def built(site_factory, extra: str = "") -> SiteFixture:
    t = site_factory(WATCH + extra)
    stack(t)
    result = t.run("cpu", STAMP, LIST, env=eessi_vars(t, "2023.06"))
    expect(result, 0)
    assert len(t.watch_state("cpu")["installs"]) == 4
    return t


def watch(
    t: SiteFixture,
    stamp: str,
    extra: tuple[str, ...] | list[str] = (),
    env: Mapping[str, str] | None = None,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[str]:
    return t.eb_pipeline(
        [
            "watch",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            stamp,
            *extra,
        ],
        env=env,
        timeout=timeout,
    )


def rebuilt_lines(before: str, after: str) -> list[str]:
    return [line.split(" --tmp-logdir=")[0] for line in after[len(before) :].splitlines()]


def wait_until_opens(proc: subprocess.Popen[str], lock: Path, timeout: float = 20.0) -> None:
    lock = lock.resolve()
    fds = Path(f"/proc/{proc.pid}/fd")
    deadline = time.monotonic() + timeout
    while True:
        try:
            entries = list(fds.iterdir())
        except OSError:
            entries = []
        for entry in entries:
            try:
                linked = Path(os.readlink(entry))
            except OSError:
                continue
            if linked == lock:
                return
            try:
                if linked.resolve() == lock:
                    return
            except OSError:
                continue
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            raise AssertionError(
                f"watch ended before opening the summary lock ({proc.returncode})\n"
                f"--- stdout ---\n{out}\n--- stderr ---\n{err}"
            )
        if time.monotonic() >= deadline:
            proc.kill()
            proc.wait(timeout=5)
            raise AssertionError("watch never opened .summary.lock")
        time.sleep(0.01)


def wait_ready(ready: ReadyFifo, proc: subprocess.Popen[str], timeout: float = 15.0) -> None:
    errors: list[BaseException] = []
    done = threading.Event()

    def _worker() -> None:
        try:
            ready.wait()
        except BaseException as exc:  # noqa: BLE001 - re-raised on caller thread
            errors.append(exc)
        finally:
            done.set()

    thread = threading.Thread(target=_worker, daemon=True)
    thread.start()
    deadline = time.monotonic() + timeout
    while not done.wait(0.05):
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            raise AssertionError(
                f"watch exited early ({proc.returncode}) before signaling readiness\n"
                f"--- stdout ---\n{out}\n--- stderr ---\n{err}"
            )
        if time.monotonic() >= deadline:
            raise AssertionError("watch did not signal readiness before timeout")
    if errors:
        raise errors[0]


def write_fifo(path: Path, data: bytes = b"x\n", timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while True:
        try:
            fd = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
            break
        except OSError as exc:
            if exc.errno != errno.ENXIO or time.monotonic() >= deadline:
                raise AssertionError(f"timed out opening fifo {path} for writing") from exc
            time.sleep(0.01)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)


def run_full_stdout(
    t: SiteFixture,
    args: list[str],
    env: Mapping[str, str],
) -> subprocess.CompletedProcess[str]:
    fd = os.open("/dev/full", os.O_WRONLY)
    try:
        return subprocess.run(
            [os.fspath(bin_path("eb-pipeline")), *args],
            env=pipeline_env(t, env),
            stdin=subprocess.DEVNULL,
            stdout=fd,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
            check=False,
        )
    finally:
        os.close(fd)


def test_run_records_what_each_install_depends_on(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    result = t.run(
        "cpu",
        STAMP,
        "Foo-1.0-GCCcore-13.2.0.eb\nBar-2.0-GCCcore-13.2.0.eb\n",
        env=eessi_vars(t, "2023.06"),
    )
    expect(result, 0)
    assert (
        "INFO [watch] cpu: recorded 2 against EESSI 2023.06 x86_64/generic: "
        "Foo/1.0-GCCcore-13.2.0, Bar/2.0-GCCcore-13.2.0"
        in result.stderr
    )
    state = t.watch_state("cpu")
    assert state["kind"] == "watch-state"
    assert state["schema_version"] == 1
    foo = state["installs"]["Foo/1.0-GCCcore-13.2.0"]
    assert foo["easyconfig"] == "Foo-1.0-GCCcore-13.2.0.eb"
    assert foo["how"] == "built"
    assert foo["run"] == STAMP
    assert foo["eessi_version"] == "2023.06"
    assert foo["software_subdir"] == "x86_64/generic"
    assert foo["modules_dirs"][0] == str(t.eessi_modules())
    assert "revision" not in foo
    cmake = foo["deps"]["CMake/3.27.6-GCCcore-13.2.0"]
    assert cmake["easyconfig"] == CMAKE
    assert cmake["class"] == "review"
    assert cmake["edge_kind"] == "builddependency"
    assert cmake["identity"].startswith("fnv1a64:")
    assert foo["deps"]["libevent/2.1.12-GCCcore-13.2.0"]["class"] == "no-rebuild"
    assert len(state["installs"]["Bar/2.0-GCCcore-13.2.0"]["deps"]) == 1
    calls = t.calls("ebstack")
    assert calls.startswith("rebuild-set --changed "), calls
    changed = calls.split()[2]
    assert not Path(changed).exists()


def test_record_keeps_content_digests_of_site_and_easyconfig_trees(site_factory) -> None:
    t = site_factory(WATCH)
    record_deps(t)
    tree = t.root / "robot"
    (tree / "f/Foo").mkdir(parents=True)
    recipe = tree / "f/Foo/Foo-1.0.eb"
    recipe.write_text("name = 'Foo'\n", encoding="utf-8")
    env = eessi_vars(t, "2023.06")
    expect(t.run("cpu", STAMP, "Foo-1.0-GCCcore-13.2.0.eb\n", env=env), 0)
    inputs = t.watch_state("cpu")["inputs"]
    assert inputs["site_file"]["path"] == str(t.site.resolve())
    assert inputs["site_file"]["size"] == t.site.stat().st_size
    assert inputs["easyconfig_trees"][0]["path"] == str(tree.resolve())
    assert inputs["easyconfig_trees"][0]["size"] == recipe.stat().st_size
    assert len(inputs["site_file"]["sha256"]) == 64
    assert len(inputs["easyconfig_trees"][0]["sha256"]) == 64
    stamp = recipe.stat()
    recipe.write_text("name = 'Fox'\n", encoding="utf-8")
    os.utime(recipe, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    expect(
        t.run("cpu", LATER, "Foo-1.0-GCCcore-13.2.0.eb --rebuild\n", env=env),
        0,
    )
    again = t.watch_state("cpu")["inputs"]
    assert again["site_file"] == inputs["site_file"]
    assert again["easyconfig_trees"][0]["path"] == inputs["easyconfig_trees"][0]["path"]
    assert again["easyconfig_trees"][0]["size"] == inputs["easyconfig_trees"][0]["size"]
    assert again["easyconfig_trees"][0]["sha256"] != inputs["easyconfig_trees"][0]["sha256"]


def test_run_records_the_cvmfs_revision(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    repo = t.root / "eessi"
    set_revision(repo, 41)
    env = eessi_vars(t, "2023.06")
    env["EESSI_CVMFS_REPO"] = str(repo)
    result = t.run("cpu", STAMP, "Bar-2.0-GCCcore-13.2.0.eb\n", env=env)
    expect(result, 0)
    assert (
        "INFO [watch] cpu: recorded 1 against EESSI 2023.06 x86_64/generic at revision 41: "
        "Bar/2.0-GCCcore-13.2.0"
        in result.stderr
    )
    assert t.watch_state("cpu")["installs"]["Bar/2.0-GCCcore-13.2.0"]["revision"] == 41


def test_an_unchanged_install_is_not_recorded_again(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    env = eessi_vars(t, "2023.06")
    expect(t.run("cpu", STAMP, "Foo-1.0-GCCcore-13.2.0.eb\n", env=env), 0)
    later = LATER
    result = t.run(
        "cpu",
        later,
        "Foo-1.0-GCCcore-13.2.0.eb\nBar-2.0-GCCcore-13.2.0.eb\n",
        env=env,
    )
    expect(result, 0)
    assert (
        "INFO [watch] cpu: 1 line(s) left their install as it was and are not recorded again"
        in result.stderr
    )
    assert "recorded 1 against EESSI 2023.06 x86_64/generic: Bar/2.0-GCCcore-13.2.0" in result.stderr
    state = t.watch_state("cpu")
    assert state["installs"]["Foo/1.0-GCCcore-13.2.0"]["run"] == STAMP
    assert state["installs"]["Bar/2.0-GCCcore-13.2.0"]["run"] == later
    expect(t.run("cpu", "20260103_000000", "Foo-1.0-GCCcore-13.2.0.eb --rebuild\n", env=env), 0)
    assert t.watch_state("cpu")["installs"]["Foo/1.0-GCCcore-13.2.0"]["run"] == "20260103_000000"


def test_without_eb_stack_or_eessi_the_run_warns(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    env = eessi_vars(t, "2023.06")
    env["PATH"] = f"{t.stubs}:/usr/bin:/bin"
    (t.stubs / "eb-stack").unlink()
    result = t.run("cpu", STAMP, "Foo-1.0-GCCcore-13.2.0.eb\n", env=env)
    expect(result, 0)
    assert (
        "WARN [watch] cpu: Foo/1.0-GCCcore-13.2.0 not recorded: eb-stack tells what an install "
        "depends on, and cannot run `eb-stack --version`"
        in result.stderr
    )
    assert "no EESSI change under them is seen until watch --adopt records them" in result.stderr
    assert not (t.root / "install/.eb-pipeline-watch/cpu.json").exists()

    t = site_factory(WATCH_BARE)
    record_deps(t)
    result = t.run(
        "cpu",
        STAMP,
        "Foo-1.0-GCCcore-13.2.0.eb\n",
        env={"STUB_EB_INSTALL": "1"},
    )
    expect(result, 0)
    assert (
        "not recorded: no EESSI in the module environment of target cpu: EESSI_VERSION is unset"
        in result.stderr
    )


def test_a_failed_record_keeps_work_without_the_environment(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    env = eessi_vars(t, "2023.06")
    env["STUB_EB_STACK_FAIL"] = "1"
    env["EB_PIPELINE_WEBHOOK"] = "https://hooks.example.org/hook/s3cr3t"
    result = t.run("cpu", STAMP, "Foo-1.0-GCCcore-13.2.0.eb\n", env=env)
    expect(result, 0)
    assert "WARN [watch] cpu: Foo/1.0-GCCcore-13.2.0 not recorded: " in result.stderr
    work = t.root / "scratch/eb-pipeline-watch/cpu" / STAMP / "record"
    assert (work / "eessi-probe.log").is_file(), result.stderr
    for dirpath, _dirs, files in os.walk(work):
        for name in files:
            blob = Path(dirpath, name).read_bytes()
            assert b"s3cr3t" not in blob, name


def test_a_record_stopped_by_its_job_directory_quotes_why(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    local = t.with_job_dirs()
    env = eessi_vars(t, "2023.06")
    result = t.run("cpu", STAMP, "Bar-2.0-GCCcore-13.2.0.eb\n", env=env)
    expect(result, 0)
    assert (
        "INFO [watch] cpu: recorded 1 against EESSI 2023.06 x86_64/generic: Bar/2.0-GCCcore-13.2.0"
        in result.stderr
    )
    state = t.root / "install/.eb-pipeline-watch/cpu.json"
    recorded = state.read_bytes()
    later = LATER
    stopped = dict(env)
    stopped["STUB_NO_JOB_DIR"] = "watch"
    result = t.run("cpu", later, "Foo-1.0-GCCcore-13.2.0.eb\n", env=stopped)
    expect(result, 0)
    job = (t.root / "srun.jobs").read_text(encoding="utf-8").strip()
    work = t.root / "scratch/eb-pipeline-watch/cpu" / later / "record"
    want = (
        "WARN [watch] cpu: Foo/1.0-GCCcore-13.2.0 not recorded: the module environment of "
        f"target cpu did not load (exit 1); its output is in {work / 'eessi-probe.log'}: "
        f'"eb-pipeline: job {job} has no directory {local}/alice.{job} that it can write to, '
        'which filesystems.job_dir names"; no EESSI change under them is seen until '
        f"watch --adopt records them\nINFO [summary] cpu: summary.json and summary.html "
        f"written in {t.run_dir(later)}\n"
    )
    assert result.stderr.endswith(want), f"{want} does not end\n{result.stderr}"
    body = json.loads((t.root / "result-cpu.json").read_text(encoding="utf-8"))
    assert body["lines"][0]["status"] == "success"
    assert state.read_bytes() == recorded
    assert sorted(path.name for path in work.iterdir()) == ["eessi-probe.log"]
    assert later not in t.calls("ebstack")


def test_a_rebuild_set_stopped_by_its_job_directory_quotes_why(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    record_deps(t)
    local = t.with_job_dirs()
    env = eessi_vars(t, "2023.06")
    env["STUB_NO_JOB_DIR"] = "rebuild-set"
    result = t.run("cpu", STAMP, "Foo-1.0-GCCcore-13.2.0.eb\n", env=env)
    expect(result, 0)
    job = (t.root / "srun.jobs").read_text(encoding="utf-8").strip()
    work = t.root / "scratch/eb-pipeline-watch/cpu" / STAMP / "record"
    want = (
        "WARN [watch] cpu: Foo/1.0-GCCcore-13.2.0 not recorded: eb-stack rebuild-set exited 1; "
        f"its output is in {work / 'rebuild-set.log'}: "
        f'"eb-pipeline: job {job} has no directory {local}/alice.{job} that it can write to, '
        'which filesystems.job_dir names"; no EESSI change under them is seen until '
        f"watch --adopt records them\nINFO [summary] cpu: summary.json and summary.html "
        f"written in {t.run_dir(STAMP)}\n"
    )
    assert result.stderr.endswith(want), f"{want} does not end\n{result.stderr}"
    assert not (t.root / "install/.eb-pipeline-watch/cpu.json").exists()
    assert t.calls("ebstack") == ""


def test_watch_paths_must_be_absolute(site_factory) -> None:
    t = site_factory(
        '[watch]\nstate_dir = "state"\nmodules_dirs = ["@ROOT@/eessi", "rel"]\n'
    )
    result = t.eb_pipeline(["check", "--site", str(t.site)])
    expect(result, 2)
    assert "watch.state_dir: `state` is not an absolute path" in result.stderr
    assert "watch.modules_dirs: `rel` is not an absolute path" in result.stderr
    assert "eessi`" not in result.stderr


def test_the_watch_state_dir_takes_target_only(site_factory) -> None:
    t = site_factory('[watch]\nstate_dir = "@ROOT@/state/{target}"\n')
    expect(t.eb_pipeline(["check", "--site", str(t.site)]), 0)
    t = site_factory('[watch]\nstate_dir = "@ROOT@/state/{user}.{job}"\n')
    result = t.eb_pipeline(["check", "--site", str(t.site)])
    expect(result, 2)
    for placeholder in ("{user}", "{job}"):
        assert (
            f"watch.state_dir: unknown placeholder {placeholder}; known: {{target}}"
            in result.stderr
        )


def test_malformed_rebuild_set_names_the_producer_and_path(site_factory) -> None:
    t = built(site_factory)
    change(t)
    env = eessi_vars(t, "2023.06")
    env["STUB_REBUILD_SET_JSON"] = "{"
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 1)
    assert "eb-stack rebuild-set wrote invalid JSON to" in result.stderr
    assert "rebuild-set.json: EOF while parsing an object" in result.stderr


def test_malformed_shard_plan_names_the_producer_and_path(site_factory) -> None:
    t = built(site_factory)
    change(t)
    env = eessi_vars(t, "2023.06")
    env["STUB_SHARD_PLAN_JSON"] = "{"
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 1)
    assert "eb-stack stack shard wrote invalid JSON to" in result.stderr
    assert "plan.json: EOF while parsing an object" in result.stderr


def test_signal_while_watch_waits_for_the_summary_lock_preserves_signal_exit(site_factory) -> None:
    t = built(site_factory)
    change(t)
    env = eessi_vars(t, "2023.06")
    lock = t.root / f"logs/{LATER}/.summary.lock"
    lock.parent.mkdir(parents=True)
    result_path = t.root / "watch-result.json"
    with LockHolder(lock) as held:
        proc = subprocess.Popen(
            [
                os.fspath(bin_path("eb-pipeline")),
                "watch",
                "--site",
                str(t.site),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--log-stamp",
                LATER,
                "--result",
                str(result_path),
            ],
            env=pipeline_env(t, env),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            wait_until_opens(proc, lock.resolve())
            assert proc.pid is not None
            os.kill(proc.pid, signal.SIGTERM)
            held.release()
            stdout, stderr = proc.communicate(timeout=20)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
    assert proc.returncode == 143, stderr
    body = json.loads(result_path.read_text(encoding="utf-8"))
    assert body["interrupted_by"] == "SIGTERM", body
    assert body["exit_code"] == 143, body
    assert stdout is not None


def test_an_unwritable_run_summary_still_writes_the_result(site_factory) -> None:
    t = built(site_factory)
    change(t)
    summary = t.run_dir(LATER) / "summary.json"
    summary.parent.joinpath("cpu").mkdir(parents=True)
    summary.mkdir()
    result_path = t.root / "watch-result.json"
    result = watch(t, LATER, ["--result", str(result_path)], eessi_vars(t, "2023.06"))
    expect(result, 1)
    assert "cannot write run summary:" in result.stderr
    assert str(summary) in result.stderr
    assert summary.is_dir()
    written = json.loads(result_path.read_text(encoding="utf-8"))
    assert written["kind"] == "result"
    assert written["target"] == "cpu"
    assert written["exit_code"] == 0


def test_watch_outputs_refuse_input_and_each_other_before_writing(tmp_path: Path) -> None:
    site = tmp_path / "site.toml"
    site_bytes = b"keep site bytes\n"
    site.write_bytes(site_bytes)
    site_alias = tmp_path / "watch-plan.json"
    site_alias.symlink_to(site)
    command = run_bin(
        "eb-pipeline",
        [
            "watch",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--plan-out",
            site_alias,
        ],
    )
    assert command.returncode == 2
    assert command.stdout == ""
    assert "--site and --plan-out must name different files" in command.stderr
    assert site.read_bytes() == site_bytes

    shared = tmp_path / "watch-output.json"
    command = run_bin(
        "eb-pipeline",
        [
            "watch",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--plan-out",
            shared,
            "--result",
            shared,
        ],
    )
    assert command.returncode == 2
    assert command.stdout == ""
    assert "--result and --plan-out must name different files" in command.stderr
    assert not shared.exists()
    assert site.read_bytes() == site_bytes

    result_alias = tmp_path / "watch-result.json"
    os.link(site, result_alias)
    command = run_bin(
        "eb-pipeline",
        [
            "watch",
            "--site",
            site,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--result",
            result_alias,
        ],
    )
    assert command.returncode == 2
    assert command.stdout == ""
    assert "--site and --result must name different files" in command.stderr
    assert site.read_bytes() == site_bytes


def test_a_newer_generation_directory_exits_75(site_factory) -> None:
    t = built(site_factory)
    repo = t.root / "eessi"
    (repo / "versions/2023.06").mkdir(parents=True)
    (repo / "versions/2026.06").mkdir()
    (repo / "versions/notes").write_text("not a generation\n", encoding="utf-8")
    env = eessi_vars(t, "2023.06")
    env["EESSI_CVMFS_REPO"] = str(repo)
    calls = t.calls("ebstack")
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 75)
    assert "2026.06" in result.stderr
    assert "does not ask eb-stack" in result.stderr
    assert t.calls("ebstack") == calls


def test_without_an_eessi_change_watch_rebuilds_nothing(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    builds = t.calls("eb")
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 0)
    assert result.stdout == UNAFFECTED
    result = watch(t, LATER, [], env)
    expect(result, 0)
    assert result.stdout == ""
    assert (
        "INFO [watch] cpu: EESSI 2023.06 x86_64/generic: 4 recorded installs, 0 to rebuild"
        in result.stderr
    )
    assert t.calls("eb") == builds
    assert not t.run_dir(LATER).exists()


def test_abi_drift_absent_or_disabled_keeps_output_and_state(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    state_path = t.root / "install/.eb-pipeline-watch/cpu.json"
    before_state = state_path.read_bytes()
    before = expect(watch(t, LATER, ["--dry-run"], env), 0)
    text = t.site.read_text(encoding="utf-8")
    t.site.write_text(text + "\n[watch.abi_drift]\nenabled = false\n", encoding="utf-8")
    after = expect(watch(t, LATER, ["--dry-run"], env), 0)
    assert after.stdout == before.stdout
    assert after.stderr == before.stderr
    assert state_path.read_bytes() == before_state


def test_abi_drift_can_trigger_selective_rebuilds(site_factory) -> None:
    t = built(
        site_factory,
        """
[watch.abi_drift]
enabled = true
[watch.abi_drift.probe]
glibc = ["printenv", "GLIBC_ABI"]
[watch.abi_drift.providers]
glibc = ["CMake-3.27.6-GCCcore-13.2.0.eb"]
""",
    )
    env = eessi_vars(t, "2023.06")
    env["GLIBC_ABI"] = "2.39"
    expect(watch(t, LATER, [], env), 0)
    assert t.watch_state("cpu")["abi_baseline"]["fields"]["glibc"] == "2.39"
    env["GLIBC_ABI"] = "2.40"
    result = expect(watch(t, "20260103_000000", ["--dry-run"], env), 0)
    assert "host ABI changed in 1 field(s): glibc" in result.stderr
    assert "2 to rebuild" in result.stdout
    assert "CMake/3.27.6-GCCcore-13.2.0 changed (review, glibc:builddependency)" in result.stdout
    assert any("abi-drift.changed" in line for line in t.calls("ebstack").splitlines())


def test_abi_drift_does_not_hide_a_gone_install(site_factory) -> None:
    t = built(
        site_factory,
        """
[watch.abi_drift]
enabled = true
[watch.abi_drift.probe]
glibc = ["printenv", "GLIBC_ABI"]
[watch.abi_drift.providers]
glibc = ["CMake-3.27.6-GCCcore-13.2.0.eb"]
""",
    )
    env = eessi_vars(t, "2023.06")
    env["GLIBC_ABI"] = "2.39"
    expect(watch(t, LATER, [], env), 0)
    (t.root / "install/modules/all/Bar/2.0-GCCcore-13.2.0.lua").unlink()
    env["GLIBC_ABI"] = "2.40"
    result = expect(watch(t, "20260103_000002", ["--dry-run"], env), 0)
    assert "1 gone" in result.stdout
    assert "gone, dropped from the record:\n      Bar/2.0-GCCcore-13.2.0" in result.stdout


def test_abi_drift_refuses_changed_fields_without_providers(site_factory) -> None:
    t = built(
        site_factory,
        """
[watch.abi_drift]
enabled = true
[watch.abi_drift.probe]
glibc = ["printenv", "GLIBC_ABI"]
""",
    )
    env = eessi_vars(t, "2023.06")
    env["GLIBC_ABI"] = "2.39"
    expect(watch(t, LATER, [], env), 0)
    env["GLIBC_ABI"] = "2.40"
    result = watch(t, "20260103_000001", ["--dry-run"], env)
    expect(result, 78)
    assert "watch.abi_drift.probe.glibc changed" in result.stderr


def test_cvmfs_revision_skips_module_compare_until_it_changes(site_factory) -> None:
    t = site_factory(WATCH)
    stack(t)
    repo = t.root / "eessi"
    set_revision(repo, 41)
    env = eessi_vars(t, "2023.06")
    env["EESSI_CVMFS_REPO"] = str(repo)
    expect(t.run("cpu", STAMP, LIST, env=env), 0)
    assert t.watch_state("cpu")["installs"]["Foo/1.0-GCCcore-13.2.0"]["revision"] == 41
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    calls = t.calls("ebstack")
    plan = t.root / "plan.json"
    result = watch(t, LATER, ["--dry-run", "--plan-out", str(plan)], env)
    expect(result, 0)
    assert result.stdout.startswith(
        "EESSI 2023.06 x86_64/generic at revision 41, as recorded: "
        "4 recorded installs, 0 to rebuild, 0 kept, 4 unaffected, 0 gone\nunaffected:\n"
    )
    body = json.loads(plan.read_text(encoding="utf-8"))
    assert body["outcome"] == "unchanged"
    assert t.calls("ebstack") == calls
    set_revision(repo, 42)
    result = expect(watch(t, LATER, ["--dry-run"], env), 0)
    assert result.stdout.startswith(
        "EESSI 2023.06 x86_64/generic at revision 42: "
        "4 recorded installs, 2 to rebuild, 0 kept, 2 unaffected, 0 gone\n"
    )


def test_dry_run_prints_the_targeted_rebuild_in_eb_stack_order(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    state_path = t.root / "install/.eb-pipeline-watch/cpu.json"
    before = state_path.read_text(encoding="utf-8")
    builds = t.calls("eb")
    change(t)
    plan = t.root / "plan.json"
    result = watch(t, LATER, ["--dry-run", "--plan-out", str(plan)], env)
    expect(result, 0)
    assert result.stdout == PLAN
    assert "INFO [watch] cpu: dry run: nothing rebuilt; eb-stack's files are in " in result.stderr
    body = json.loads(plan.read_text(encoding="utf-8"))
    assert body["kind"] == "watch-plan"
    assert body["schema_version"] == 1
    assert body["outcome"] == "rebuild"
    assert body["eessi"]["version"] == "2023.06"
    assert body["rebuild"] == [
        "Foo-1.0-GCCcore-13.2.0.eb --rebuild",
        "Qux-4.0-GCCcore-13.2.0.eb --rebuild",
        UNZIP,
        BAZ_REBUILD,
    ]
    bar = next(item for item in body["installs"] if item["module"] == "Bar/2.0-GCCcore-13.2.0")
    assert bar["action"] == "keep"
    assert bar["changes"][0]["change"] == "changed"
    calls = t.calls("ebstack")
    cascade = next(line for line in calls.splitlines() if "cascade.changed" in line)
    assert cascade.startswith("rebuild-set --changed "), cascade
    changed = cascade.split()[2]
    assert Path(changed).read_text(encoding="utf-8") == (
        "Baz-3.0-GCCcore-13.2.0.eb\nFoo-1.0-GCCcore-13.2.0.eb\n"
    )
    shard = next(line for line in calls.splitlines() if line.startswith("stack shard"))
    robot = f"--shards 1 --easyconfigs {t.root}/robot --easyconfigs "
    assert robot in shard, shard
    assert t.calls("eb") == builds
    assert state_path.read_text(encoding="utf-8") == before


def test_a_rebuild_line_leaves_a_parenthesis_and_a_star_bare(site_factory) -> None:
    t = site_factory(WATCH)
    stack(t)
    env = eessi_vars(t, "2023.06")
    listed = (
        "Foo-1.0-GCCcore-13.2.0.eb --filter-deps=foo(bar) --opt=a*b --comment=\"it's\"\n"
        "Bar-2.0-GCCcore-13.2.0.eb\n"
        "Baz-3.0-GCCcore-13.2.0.eb\n"
        "Qux-4.0-GCCcore-13.2.0.eb\n"
    )
    expect(t.run("cpu", STAMP, listed, env=env), 0)
    assert t.watch_state("cpu")["installs"]["Foo/1.0-GCCcore-13.2.0"]["args"] == [
        "--filter-deps=foo(bar)",
        "--opt=a*b",
        "--comment=it's",
    ]
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    plan = t.root / "paren-plan.json"
    expect(watch(t, LATER, ["--dry-run", "--plan-out", str(plan)], env), 0)
    body = json.loads(plan.read_text(encoding="utf-8"))
    foo = next(line for line in body["rebuild"] if line.startswith("Foo-"))
    assert foo == (
        "Foo-1.0-GCCcore-13.2.0.eb --filter-deps=foo(bar) --opt=a*b "
        "\"--comment=it's\" --rebuild"
    )


def test_watch_rebuilds_only_the_installs_the_change_reaches(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    builds = t.calls("eb")
    change(t)
    result = expect(watch(t, LATER, [], env), 0)
    assert result.stdout == ""
    for line in PLAN.splitlines():
        assert f"INFO [watch] cpu: {line}\n" in result.stderr, line
    assert rebuilt_lines(builds, t.calls("eb")) == [
        "Foo-1.0-GCCcore-13.2.0.eb --rebuild",
        "Qux-4.0-GCCcore-13.2.0.eb --rebuild",
        UNZIP,
        "Baz-3.0-GCCcore-13.2.0.eb --try-amend=configopts=-DX=OFF -DY=OFF --rebuild",
    ]
    assert (
        "INFO [watch] cpu: recorded 4 against EESSI 2023.06 x86_64/generic: "
        "Foo/1.0-GCCcore-13.2.0, Qux/4.0-GCCcore-13.2.0, UnZip/6.0-GCCcore-13.2.0, "
        "Baz/3.0-GCCcore-13.2.0"
        in result.stderr
    )
    log_dir = t.run_dir(LATER) / "cpu"
    assert (log_dir / "watch.list").read_text(encoding="utf-8") == (
        "Foo-1.0-GCCcore-13.2.0.eb --rebuild\n"
        "Qux-4.0-GCCcore-13.2.0.eb --rebuild\n"
        f"{UNZIP}\n{BAZ_REBUILD}\n"
    )
    assert (log_dir / "watch-plan.json").is_file()
    entry = t.summary(LATER)["targets"][0]
    assert entry["command"] == "watch"
    assert entry["status"] == "success"
    assert entry["list"] == str(log_dir / "watch.list")
    assert entry["watch"]["outcome"] == "rebuild"
    assert len(entry["packages"]) == 4
    page = (t.run_dir(LATER) / "summary.html").read_text(encoding="utf-8")
    assert "<details><summary>The plan of <code>watch</code></summary>" in page
    installs = t.watch_state("cpu")["installs"]
    assert installs["UnZip/6.0-GCCcore-13.2.0"]["how"] == "built"
    assert installs["Foo/1.0-GCCcore-13.2.0"]["run"] == LATER
    assert installs["Bar/2.0-GCCcore-13.2.0"]["run"] == STAMP
    assert installs["Baz/3.0-GCCcore-13.2.0"]["deps"] == {}
    assert installs["Baz/3.0-GCCcore-13.2.0"]["args"] == ["--try-amend=configopts=-DX=OFF -DY=OFF"]
    assert "args" not in installs["Foo/1.0-GCCcore-13.2.0"]
    later = expect(watch(t, "20260103_000000", ["--dry-run"], env), 0)
    assert later.stdout.startswith(
        "EESSI 2023.06 x86_64/generic: 5 recorded installs, 0 to rebuild, 0 kept, 5 unaffected, 0 gone\n"
    )


def test_selector_rebuild_builds_every_line_of_its_list(site_factory) -> None:
    t = site_factory(WATCH)
    text = t.site.read_text(encoding="utf-8").replace(
        'name = "cpu"\n',
        'name = "cpu"\n[targets.select]\noption = "--only-targets"\n'
        'value = "cpu"\nwhen_absent = "none"\nstrip = true\n',
        1,
    )
    t.site.write_text(text, encoding="utf-8")
    stack(t)
    env = eessi_vars(t, "2023.06")
    listed = (
        "Foo-1.0-GCCcore-13.2.0.eb --only-targets=cpu\n"
        "Bar-2.0-GCCcore-13.2.0.eb --only-targets=gpu\n"
        "Baz-3.0-GCCcore-13.2.0.eb --only-targets=gpu,cpu --try-amend=x=1\n"
    )
    expect(t.run("cpu", STAMP, listed, env=env), 0)
    installs = t.watch_state("cpu")["installs"]
    assert "args" not in installs["Foo/1.0-GCCcore-13.2.0"]
    assert installs["Baz/3.0-GCCcore-13.2.0"]["args"] == ["--try-amend=x=1"]
    assert "Bar/2.0-GCCcore-13.2.0" not in installs
    builds = t.calls("eb")
    change(t)
    expect(watch(t, LATER, [], env), 0)
    assert rebuilt_lines(builds, t.calls("eb")) == [
        "Foo-1.0-GCCcore-13.2.0.eb --rebuild",
        UNZIP,
        "Baz-3.0-GCCcore-13.2.0.eb --try-amend=x=1 --rebuild",
    ]
    assert "deselected" not in t.summary(LATER)["targets"][0]


def test_a_failed_rebuild_is_planned_again(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    change(t)
    failing = dict(env)
    failing["STUB_EB_FAIL"] = "Qux-4.0-GCCcore-13.2.0"
    expect(watch(t, LATER, [], failing), 1)
    assert t.summary(LATER)["targets"][0]["status"] == "failed"
    pending = t.watch_state("cpu")["installs"]["Qux/4.0-GCCcore-13.2.0"]["pending"][0]
    assert pending["module"] == "Foo/1.0-GCCcore-13.2.0"
    assert pending["change"] == "rebuilt"
    (t.root / "missing.txt").unlink()
    result = expect(watch(t, "20260103_000000", ["--dry-run"], env), 0)
    assert result.stdout.startswith(
        "EESSI 2023.06 x86_64/generic: 5 recorded installs, 1 to rebuild, 0 kept, 4 unaffected, 0 gone\n"
    )
    assert "   1. Qux/4.0-GCCcore-13.2.0    Foo/1.0-GCCcore-13.2.0 rebuilt" in result.stdout


def test_rebuild_review_false_keeps_review_items(site_factory) -> None:
    t = built(site_factory, "rebuild_review = false\n")
    env = eessi_vars(t, "2023.06")
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    result = expect(watch(t, LATER, ["--dry-run"], env), 0)
    assert "1 kept, 3 unaffected" in result.stdout
    assert (
        "WARN [watch] cpu: Foo/1.0-GCCcore-13.2.0 kept although "
        "CMake/3.27.6-GCCcore-13.2.0 changed (review), as rebuild_review = false"
        in result.stderr
    )


def test_a_new_eessi_version_is_refused(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2025.06")
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 78)
    assert (
        "ERROR [main] -: the module environment of target cpu loads EESSI 2025.06 x86_64/generic, "
        "and 4 of 4 recorded installs were built against EESSI 2023.06 x86_64/generic; "
        "a rebuild in place would mix the two: build the stack for the new EESSI "
        "(eb-stack stack gap lists what it lacks), then record it with watch --adopt"
        in result.stderr
    )
    assert result.stdout.startswith(
        "Bar/2.0-GCCcore-13.2.0  built against EESSI 2023.06 x86_64/generic\n"
    )
    expect(watch(t, LATER, ["--adopt"], env), 0)
    state = t.watch_state("cpu")
    assert state["installs"]["Foo/1.0-GCCcore-13.2.0"]["eessi_version"] == "2025.06"
    assert state["installs"]["Foo/1.0-GCCcore-13.2.0"]["how"] == "adopted"


def test_eessi_subdir_mismatch_is_refused(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    env["EESSI_SOFTWARE_SUBDIR"] = "x86_64/amd/zen4"
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 78)
    assert (
        "loads EESSI 2023.06 x86_64/amd/zen4, and 4 of 4 recorded installs were built against "
        "EESSI 2023.06 x86_64/generic"
        in result.stderr
    )
    assert result.stdout.startswith(
        "Bar/2.0-GCCcore-13.2.0  built against EESSI 2023.06 x86_64/generic\n"
    )
    assert "a rebuild in place would mix the two" in result.stderr


def test_watch_dry_run_names_stdout_when_dev_full(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2025.06")
    result = run_full_stdout(
        t,
        [
            "watch",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            LATER,
            "--dry-run",
        ],
        env,
    )
    assert result.returncode == 1, result.stderr
    assert "cannot write stdout" in result.stderr
    assert not (t.root / "scratch/eb-pipeline-watch/cpu" / LATER / "plan").exists()


def test_watch_adopt_dry_run_removes_work_when_stdout_is_full(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2025.06")
    result = run_full_stdout(
        t,
        [
            "watch",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            LATER,
            "--adopt",
            "--dry-run",
        ],
        env,
    )
    assert result.returncode == 1, result.stderr
    assert "cannot write stdout" in result.stderr
    assert not (t.root / "scratch/eb-pipeline-watch/cpu" / LATER / "plan").exists()


def test_without_eb_stack_watch_refuses_to_guess_the_rest(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    env["PATH"] = f"{t.stubs}:/usr/bin:/bin"
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    (t.stubs / "eb-stack").unlink()
    builds = t.calls("eb")
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 78)
    assert result.stdout == NO_STACK_STDOUT
    assert "cannot run `eb-stack --version`" in result.stderr
    assert (
        "without it neither the order of the rebuild nor the installs that depend on it are known, "
        "and nothing is rebuilt"
        in result.stderr
    )
    plan = t.root / "refused-plan.json"
    with_plan = watch(t, LATER, ["--dry-run", "--plan-out", str(plan)], env)
    assert with_plan.returncode == result.returncode
    assert with_plan.stdout == result.stdout
    assert with_plan.stderr == result.stderr
    body = json.loads(plan.read_text(encoding="utf-8"))
    assert body["kind"] == "watch-plan"
    assert body["outcome"] == "rebuild"
    assert body["rebuild"] == []
    foo = next(item for item in body["installs"] if item["module"] == "Foo/1.0-GCCcore-13.2.0")
    assert foo["action"] == "rebuild"
    assert t.calls("eb") == builds


def test_vanished_dependency_without_a_robot_tree_writes_the_plan(site_factory) -> None:
    t = site_factory(WATCH_BARE)
    stack(t)
    env = eessi_vars(t, "2023.06")
    expect(t.run("cpu", STAMP, LIST, env=env), 0)
    change(t)
    plan = t.root / "vanished-plan.json"
    builds = t.calls("eb")
    result = watch(t, LATER, ["--dry-run", "--plan-out", str(plan)], env)
    expect(result, 78)
    assert "eb-stack has no easyconfig tree to plan its local build from" in result.stderr
    body = json.loads(plan.read_text(encoding="utf-8"))
    assert body["kind"] == "watch-plan"
    assert body["outcome"] == "rebuild"
    assert body["rebuild"] == []
    baz = next(item for item in body["installs"] if item["module"] == "Baz/3.0-GCCcore-13.2.0")
    assert baz["action"] == "rebuild"
    assert baz["changes"][0]["change"] == "vanished"
    assert t.calls("eb") == builds


def test_watch_refuses_a_fifo_watch_lock_promptly(site_factory) -> None:
    t = site_factory(WATCH)
    stack(t)
    env = eessi_vars(t, "2023.06")
    state_dir = t.root / "install/.eb-pipeline-watch"
    state_dir.mkdir(parents=True, exist_ok=True)
    lock = state_dir / "cpu.watch.lock"
    os.mkfifo(lock, 0o600)
    result = watch(t, LATER, [], env, timeout=10.0)
    assert result.returncode != 0, result.stderr
    assert f"{lock}: not a regular file" in result.stderr, result.stderr
    assert stat.S_ISFIFO(lock.lstat().st_mode)


def test_watch_refuses_without_its_table_and_on_lock_contention(site_factory) -> None:
    t = site_factory("")
    env = eessi_vars(t, "2023.06")
    result = watch(t, LATER, [], env)
    expect(result, 78)
    assert (
        "the site has no [watch] table, or it is disabled, so no install is recorded to watch"
        in result.stderr
    )

    t = site_factory(WATCH)
    stack(t)
    env = eessi_vars(t, "2023.06")
    result = expect(watch(t, LATER, [], env), 0)
    assert "WARN [watch] cpu: no install is recorded in " in result.stderr

    state_dir = t.root / "install/.eb-pipeline-watch"
    state_dir.mkdir(parents=True, exist_ok=True)
    with LockHolder(state_dir / "cpu.watch.lock"):
        result = watch(t, LATER, [], env)
    expect(result, 75)
    assert "another watch of target cpu holds " in result.stderr

    gone = dict(env)
    gone["EESSI_MODULEPATH"] = "/nonexistent/modules/all"
    result = watch(t, LATER, [], gone)
    expect(result, 75)
    assert "cannot read the EESSI module tree /nonexistent/modules/all" in result.stderr

    result = watch(t, LATER, [], {})
    expect(result, 78)
    assert "no EESSI in the module environment of target cpu: EESSI_VERSION is unset" in result.stderr


def test_a_probe_stopped_by_its_job_directory_quotes_why(site_factory) -> None:
    t = site_factory(WATCH)
    stack(t)
    local = t.with_job_dirs(SRUN)
    env = eessi_vars(t, "2023.06")
    log = t.root / "scratch/eb-pipeline-watch/cpu" / LATER / "plan/eessi-probe.log"
    error = (
        "ERROR [main] -: the module environment of target cpu did not load (exit 1); "
        f"its output is in {log}"
    )
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 75)
    want = (
        f'{error}: "eb-pipeline: job 4242 has no directory {local}/alice.4242 that it can '
        'write to, which filesystems.job_dir names"\n'
    )
    assert result.stderr.endswith(want), f"{want} does not end\n{result.stderr}"

    refused = dict(env)
    refused["STUB_SRUN_REFUSE"] = "1"
    result = watch(t, LATER, ["--dry-run"], refused)
    expect(result, 75)
    assert result.stderr.endswith(f"{error}\n"), result.stderr

    (local / "alice.4242").mkdir(parents=True)
    expect(watch(t, LATER, ["--dry-run"], env), 0)


def test_a_stack_shard_stopped_by_its_job_directory_quotes_why(site_factory) -> None:
    t = built(site_factory)
    local = t.with_job_dirs()
    env = eessi_vars(t, "2023.06")
    change(t)
    env["STUB_NO_JOB_DIR"] = "shard"
    result = watch(t, LATER, ["--dry-run"], env)
    expect(result, 1)
    job = (t.root / "srun.jobs").read_text(encoding="utf-8").strip()
    log = t.root / "scratch/eb-pipeline-watch/cpu" / LATER / "plan/order.log"
    want = (
        "ERROR [main] -: eb-stack stack shard exited 1; "
        f"its output is in {log}: "
        f'"eb-pipeline: job {job} has no directory {local}/alice.{job} that it can write to, '
        'which filesystems.job_dir names"\n'
    )
    assert result.stderr.endswith(want), f"{want} does not end\n{result.stderr}"
    calls = t.calls("ebstack")
    assert "cascade.changed" in calls
    assert not any(line.startswith("stack shard") for line in calls.splitlines())


def test_adopt_records_installs_no_run_recorded(site_factory) -> None:
    t = site_factory(WATCH)
    stack(t)
    env = eessi_vars(t, "2023.06")
    env["PATH"] = f"{t.stubs}:/usr/bin:/bin"
    (t.stubs / "eb-stack").rename(t.root / "eb-stack")
    result = t.run("cpu", STAMP, LIST, env=env)
    expect(result, 0)
    assert "not recorded" in result.stderr
    (t.root / "eb-stack").rename(t.stubs / "eb-stack")

    result = expect(watch(t, LATER, ["--adopt", "--dry-run"], env), 0)
    assert result.stdout == (
        "Bar/2.0-GCCcore-13.2.0\n"
        "Baz/3.0-GCCcore-13.2.0\n"
        "Foo/1.0-GCCcore-13.2.0\n"
        "Qux/4.0-GCCcore-13.2.0\n"
    )
    assert not (t.root / "install/.eb-pipeline-watch/cpu.json").exists()

    result = expect(watch(t, LATER, ["--adopt"], env), 0)
    assert (
        "INFO [watch] cpu: adopted 4 against EESSI 2023.06 x86_64/generic: "
        "Bar/2.0-GCCcore-13.2.0, Baz/3.0-GCCcore-13.2.0, Foo/1.0-GCCcore-13.2.0, Qux/4.0-GCCcore-13.2.0"
        in result.stderr
    )
    foo = t.watch_state("cpu")["installs"]["Foo/1.0-GCCcore-13.2.0"]
    assert foo["how"] == "adopted"
    assert foo["easyconfig"] == "Foo-1.0-GCCcore-13.2.0.eb"
    assert foo["deps"]["CMake/3.27.6-GCCcore-13.2.0"]["class"] == "review"


def test_a_gone_module_is_dropped_from_the_record(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    (t.root / "install/modules/all/Bar/2.0-GCCcore-13.2.0.lua").unlink()
    result = expect(watch(t, LATER, [], env), 0)
    assert (
        "INFO [watch] cpu: gone, dropped from the record:\n"
        "INFO [watch] cpu:       Bar/2.0-GCCcore-13.2.0\n"
        in result.stderr
    )
    assert "Bar/2.0-GCCcore-13.2.0" not in t.watch_state("cpu")["installs"]


def test_watch_does_not_drop_an_install_recorded_while_it_rebuilds(site_factory) -> None:
    t = built(site_factory)
    env = eessi_vars(t, "2023.06")
    change(t)
    (t.root / "install/modules/all/Bar/2.0-GCCcore-13.2.0.lua").unlink()
    real_eb = t.stubs / "eb-real"
    (t.stubs / "eb").rename(real_eb)
    ready = ReadyFifo(t.root / "watch.ready.fifo")
    release = t.root / "watch-continue"
    os.mkfifo(release, 0o600)
    write_exec(
        t.stubs / "eb",
        f"""#!/bin/sh
case " $* " in
  *" Foo-1.0-GCCcore-13.2.0.eb "*)
    printf x > "$STUB_READY_FIFO"
    read _ < "$STUB_DIR/watch-continue"
    ;;
esac
exec "{real_eb}" "$@"
""",
    )
    proc = subprocess.Popen(
        [
            os.fspath(bin_path("eb-pipeline")),
            "watch",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            LATER,
        ],
        env=pipeline_env(t, {**env, "STUB_READY_FIFO": str(ready.path)}),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        wait_ready(ready, proc)
        rerun = t.run("cpu", "20260103_000003", "Bar-2.0-GCCcore-13.2.0.eb\n", env=env)
        recorded = (t.root / "install/.eb-pipeline-watch/cpu.json").read_text(encoding="utf-8")
        write_fifo(release)
        stdout, stderr = proc.communicate(timeout=30)
    finally:
        ready.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
    expect(rerun, 0)
    assert "Bar/2.0-GCCcore-13.2.0" in json.loads(recorded)["installs"]
    assert proc.returncode == 0, stderr
    assert "Bar/2.0-GCCcore-13.2.0" in t.watch_state("cpu")["installs"]
    assert stdout is not None


def _audit(t: SiteFixture) -> None:
    write_exec(t.stubs / "eb-stack", EB_STACK_AUDIT)
    t.eessi_module("Foo", "1.0-GCCcore-13.2.0")


def test_findings_mode_copies_rebuild_lists(site_factory) -> None:
    t = site_factory("")
    _audit(t)
    findings = t.root / "findings.csv"
    findings.write_text(FINDINGS_CSV, encoding="utf-8")
    out_dir = t.root / "audit"
    result = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--findings",
            str(findings),
            "--out-dir",
            str(out_dir),
        ],
        env=eessi_vars(t, "2026.06"),
    )
    expect(result, 0)
    assert (out_dir / "rebuilds/CVE-2026-0001.yml").is_file()
    calls = t.calls("ebstack")
    assert "rebuild-set" in calls
    assert "stack sbom" not in calls


def test_strict_mode_fails_when_eb_stack_reports_backports(site_factory) -> None:
    t = site_factory("")
    _audit(t)
    findings = t.root / "findings.csv"
    findings.write_text(FINDINGS_CSV, encoding="utf-8")
    env = eessi_vars(t, "2026.06")
    env["STUB_BACKPORT"] = "2"
    result = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--findings",
            str(findings),
            "--strict",
            "--out-dir",
            str(t.root / "audit"),
        ],
        env=env,
    )
    expect(result, 1)
    assert "strict mode" in result.stderr


def test_cve_mode_runs_stack_sbom_and_component_reach(site_factory) -> None:
    t = site_factory('[sbom]\nenabled = true\nlock = "@ROOT@/stack.lock.json"\n')
    _audit(t)
    (t.root / "stack.lock.json").write_text('{"packages":[]}', encoding="utf-8")
    result = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--cve",
            "CVE-2026-0001",
            "--cve",
            "CVE-2026-0002",
            "--out-dir",
            str(t.root / "audit"),
        ],
        env=eessi_vars(t, "2026.06"),
    )
    expect(result, 0)
    calls = t.calls("ebstack")
    assert "stack sbom" in calls
    assert sum(line.startswith("component-reach ") for line in calls.splitlines()) == 2


def test_audit_refuses_truncated_json(site_factory) -> None:
    rows = (
        ("", "STUB_AUDIT_TRUNCATED_REBUILD_SET", True, False, "rebuild-set.json", False, True),
        (
            '[sbom]\nenabled = true\nlock = "@ROOT@/stack.lock.json"\n',
            "STUB_AUDIT_TRUNCATED_SBOM",
            False,
            True,
            "stack.cdx.json",
            True,
            False,
        ),
        (
            '[sbom]\nenabled = true\nlock = "@ROOT@/stack.lock.json"\n',
            "STUB_AUDIT_TRUNCATED_COMPONENT",
            False,
            True,
            "component-reach.json",
            False,
            False,
        ),
    )
    for site, flag, findings, lock, needle, no_reach, no_rebuilds in rows:
        t = site_factory(site)
        _audit(t)
        findings_path = t.root / "findings.csv"
        if findings:
            findings_path.write_text(FINDINGS_CSV, encoding="utf-8")
        if lock:
            (t.root / "stack.lock.json").write_text('{"packages":[]}', encoding="utf-8")
        out_dir = t.root / "audit"
        env = eessi_vars(t, "2026.06")
        env[flag] = "1"
        args = ["audit", "--site", str(t.site), "--target", "cpu"]
        if findings:
            args.extend(["--findings", str(findings_path)])
        else:
            args.extend(["--cve", "CVE-2026-0001"])
        args.extend(["--out-dir", str(out_dir)])
        result = t.eb_pipeline(args, env=env)
        assert result.returncode == 1, f"{needle}\n{result.stderr}"
        assert needle in result.stderr and "wrote invalid JSON" in result.stderr, result.stderr
        if no_rebuilds:
            assert not (out_dir / "rebuilds").exists(), needle
        if no_reach:
            assert "component-reach" not in t.calls("ebstack"), needle


def test_empty_or_control_cves_fail_before_site_loading(tmp_path: Path) -> None:
    for idx, cve in enumerate(("   ", "CVE-2026-0001\nCVE-2026-0002")):
        case_dir = tmp_path / f"case_{idx}"
        case_dir.mkdir()
        result = run_bin(
            "eb-pipeline",
            [
                "audit",
                "--site",
                "not-read.toml",
                "--target",
                "cpu",
                "--cve",
                cve,
                "--out-dir",
                "not-written",
            ],
            cwd=case_dir,
        )
        expect(result, 2)
        assert "--cve must be non-empty and contain no control characters" in result.stderr
        assert not (case_dir / "not-written").exists()


def test_audit_rejects_conflicting_or_missing_modes_and_missing_sbom_lock(site_factory) -> None:
    t = site_factory("")
    _audit(t)
    findings = t.root / "findings.csv"
    findings.write_text(FINDINGS_CSV, encoding="utf-8")
    out_dir = t.root / "audit"

    both = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--findings",
            str(findings),
            "--cve",
            "CVE-2026-0001",
            "--out-dir",
            str(out_dir),
        ],
        env=eessi_vars(t, "2026.06"),
    )
    expect(both, 2)
    assert "--findings cannot be used with --cve" in both.stderr

    neither = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--out-dir",
            str(out_dir),
        ],
        env=eessi_vars(t, "2026.06"),
    )
    expect(neither, 2)
    assert "--findings" in neither.stderr and "--cve" in neither.stderr

    no_lock = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--cve",
            "CVE-2026-0001",
            "--out-dir",
            str(out_dir),
        ],
        env=eessi_vars(t, "2026.06"),
    )
    expect(no_lock, 2)
    assert "--cve needs sbom.lock" in no_lock.stderr


def test_an_audit_helper_signal_keeps_its_exit_code(site_factory) -> None:
    t = site_factory("")
    _audit(t)
    findings = t.root / "findings.csv"
    findings.write_text(FINDINGS_CSV, encoding="utf-8")
    env = eessi_vars(t, "2026.06")
    env["STUB_AUDIT_SIGNAL"] = "TERM"
    result = t.eb_pipeline(
        [
            "audit",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--findings",
            str(findings),
            "--out-dir",
            str(t.root / "audit"),
        ],
        env=env,
    )
    expect(result, 143)
    assert "exited 143" in result.stderr


def bare_site(root: Path) -> str:
    return (
        "schema_version = 1\n"
        'kind = "site"\n'
        "[site]\n"
        'name = "t"\n'
        "[scheduler]\n"
        'kind = "local"\n'
        "[[targets]]\n"
        'name = "cpu"\n'
        "[filesystems]\n"
        f'scratch = "{root}/scratch"\n'
        f'tmp = "{root}/tmp"\n'
        f'build_path = "{root}/build"\n'
        f'install_root = "{root}/install"\n'
        f'log_root = "{root}/logs"\n'
        "[modules]\n"
        "init = []\n"
    )


def attest_site(root: Path) -> str:
    return (
        f"{bare_site(root)}"
        "[targets.route]\n"
        'kind = "command"\n'
        'command = "true"\n'
        'receipt_digest_env = "EB_ROUTE_RECEIPT"\n'
        "\n"
        "[attest]\n"
        "enabled = true\n"
        f'log_dir = "{root}/log"\n'
        f'key = "{root}/key.pem"\n'
        'origin = "example.org/inputs"\n'
        'trusted = ["example.org/inputs+abcd+AAAA"]\n'
        f'bin = "{root}/stubs/rfc9162-sidecar"\n'
        'image_digest_env = "EB_IMAGE_DIGEST"\n'
        f'easyconfigs = ["{root}/easyconfigs"]\n'
        f'easyblocks = ["{root}/easyblocks"]\n'
        f'patches = ["{root}/patches"]\n'
    )


class AttestTree:
    def __init__(self, root: Path) -> None:
        self.root = root
        stubs = root / "stubs"
        stubs.mkdir(parents=True, exist_ok=True)
        write_exec(stubs / "eb-stack", ATTEST_EB_STACK)
        write_exec(stubs / "rfc9162-sidecar", SIDECAR)
        write_exec(stubs / "eb", "#!/bin/sh\nexit 0\n")

    def run(
        self,
        args: list[str],
        vars: Mapping[str, str] | None = None,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        env: dict[str, str | None] = {
            "PATH": f"{self.root / 'stubs'}:{os.environ.get('PATH', '')}",
            "STUB_DIR": str(self.root),
            "EB_IMAGE_DIGEST": None,
            "EB_ROUTE_RECEIPT": None,
        }
        if vars:
            env.update(vars)
        return run_bin(
            "eb-pipeline",
            args,
            env=env,
            timeout=timeout,
        )


def plan_args(root: Path) -> list[str]:
    return [
        "plan",
        "--site",
        str(root / "site.toml"),
        "--list",
        str(root / "list.txt"),
        "--target",
        "cpu",
        "--build-type",
        "production",
        "--run-id",
        "R",
        "--log-stamp",
        "20260101_000000",
    ]


def prepare_attest(tree: AttestTree, easyconfig: str, key: str = "not-a-key\n") -> str:
    root = tree.root
    (root / "easyconfigs").mkdir(parents=True, exist_ok=True)
    (root / "easyblocks").mkdir(parents=True, exist_ok=True)
    (root / "patches").mkdir(parents=True, exist_ok=True)
    path = root / "easyconfigs/Foo-1.0.eb"
    path.write_text(easyconfig, encoding="utf-8")
    (root / "key.pem").write_text(key, encoding="utf-8")
    (root / "site.toml").write_text(attest_site(root), encoding="utf-8")
    (root / "list.txt").write_text("Foo-1.0.eb\n", encoding="utf-8")
    return str(path)


def attest_vars(easyconfig: str, image: str = "sha256:abc", receipt: str = "receipt-1") -> dict[str, str]:
    return {
        "STUB_EASYCONFIG": easyconfig,
        "EB_IMAGE_DIGEST": image,
        "EB_ROUTE_RECEIPT": receipt,
    }


def test_plan_refuses_a_fifo_or_directory_easyconfig(tmp_path: Path) -> None:
    for kind in ("fifo", "dir"):
        tree = AttestTree(tmp_path / kind)
        root = tree.root
        (root / "easyconfigs").mkdir()
        (root / "easyblocks").mkdir()
        (root / "patches").mkdir()
        (root / "key.pem").write_text("not-a-key\n", encoding="utf-8")
        (root / "site.toml").write_text(attest_site(root), encoding="utf-8")
        (root / "list.txt").write_text("Foo-1.0.eb\n", encoding="utf-8")
        easyconfig = root / f"resolved-{kind}"
        if kind == "fifo":
            os.mkfifo(easyconfig, 0o600)
            expected = "not a regular file"
        else:
            easyconfig.mkdir()
            expected = "Is a directory"
        shown = str(easyconfig)
        result = tree.run(plan_args(root), {"STUB_EASYCONFIG": shown}, timeout=5)
        assert result.returncode == 78, f"{kind}: {result.stderr}"
        assert result.stdout == "", kind
        assert f"cannot read {shown}" in result.stderr, result.stderr
        assert expected in result.stderr, result.stderr


def test_plan_without_attest_matches_the_baseline(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    (tree.root / "site.toml").write_text(bare_site(tree.root), encoding="utf-8")
    (tree.root / "list.txt").write_text("Foo-1.0.eb\n", encoding="utf-8")
    result = expect(tree.run(plan_args(tree.root)), 0)
    got = result.stdout.replace(str(tree.root), "@ROOT@")
    want = (FIXTURES / "plan-without-attest.json").read_text(encoding="utf-8")
    assert got == want
    disabled = bare_site(tree.root) + "\n[attest]\nenabled = false\n"
    (tree.root / "site.toml").write_text(disabled, encoding="utf-8")
    again = expect(tree.run(plan_args(tree.root)), 0)
    assert again.stdout == result.stdout
    assert "input_attestation" not in result.stdout


def test_signed_record_names_the_plan_target(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    easyconfig = prepare_attest(tree, "name = 'Foo'\n", key="k\n")
    result = expect(tree.run(plan_args(tree.root), attest_vars(easyconfig)), 0)
    document = json.loads(result.stdout)
    sha = document["input_attestation"]["record_sha256"]
    body = json.loads((tree.root / "log/inputs" / f"{sha}.json").read_text(encoding="utf-8"))
    assert body["target"] == "cpu"


def test_enabled_plan_appends_a_record_and_verify_recomputes_it(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    root = tree.root
    easyconfig = prepare_attest(
        tree,
        "name = 'Foo'\neasyblock = 'EB_Foo'\npatches = ['foo.patch']\n",
    )
    (root / "patches/foo.patch").write_text("diff\n", encoding="utf-8")
    (root / "easyblocks/eb_foo.py").write_text(
        "class EB_Foo(EasyBlock):\n    pass\n",
        encoding="utf-8",
    )
    stub = attest_vars(easyconfig)
    result = expect(tree.run(plan_args(root), stub), 0)
    plan_json = json.loads(result.stdout)
    att = plan_json["input_attestation"]
    assert len(att["record_sha256"]) == 64
    assert att["proof"]["blob"] == att["record_sha256"]
    calls = (root / "ebstack.calls").read_text(encoding="utf-8")
    assert "stack order --out " in calls and "--easyconfigs" in calls
    assert "--root Foo==1.0" in calls
    assert "srun" not in calls
    side = (root / "sidecar.calls").read_text(encoding="utf-8")
    assert "snapshot" in side
    assert "prove" in side
    record = next((root / "log/inputs").iterdir())
    body = json.loads(record.read_text(encoding="utf-8"))
    assert body["kind"] == "eb-pipeline-input-attestation-v1"
    assert body["image_digest"] == "sha256:abc"
    assert body["route_receipt"] == "receipt-1"
    assert body["easyblocks"][0]["class"] == "EB_Foo"
    assert isinstance(body["easyblocks"][0]["sha256"], str)
    assert body["patches"][0]["name"] == "foo.patch"
    assert body["list"]["kind"] == "list"

    plan_path = root / "plan.json"
    plan_path.write_bytes(result.stdout.encode("utf-8"))

    def verify_cmd(list_flags: list[str], from_path: Path = plan_path) -> list[str]:
        return [
            "verify",
            "--site",
            str(root / "site.toml"),
            *list_flags,
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--from",
            str(from_path),
        ]

    list_flag = ["--list", str(root / "list.txt")]
    verified = expect(tree.run(verify_cmd(list_flag), stub), 0)
    assert verified.stderr == ""
    assert verified.stdout == f"verified input record {att['record_sha256']}\n"

    recorded = expect(tree.run(verify_cmd(["--recorded-list"]), stub), 0)
    assert recorded.stdout == verified.stdout
    assert recorded.stderr == verified.stderr

    conflict = tree.run(verify_cmd([*list_flag, "--recorded-list"]))
    expect(conflict, 2)
    assert conflict.stdout == ""
    assert "the argument '--list <LIST>' cannot be used with '--recorded-list'" in conflict.stderr

    bad_inclusion = json.loads(result.stdout)
    bad_inclusion["input_attestation"]["proof"]["root"] = "0" * 64
    bad_inclusion_path = root / "bad-inclusion.json"
    bad_inclusion_path.write_text(json.dumps(bad_inclusion, indent=2) + "\n", encoding="utf-8")
    rejected_inclusion = tree.run(verify_cmd(list_flag, bad_inclusion_path), stub)
    expect(rejected_inclusion, 1)
    assert "inclusion proof does not meet its checkpoint root" in rejected_inclusion.stderr

    (root / "easyconfigs/Foo-1.0.eb").write_text(
        "name = 'Foo'\neasyblock = 'EB_Foo'\npatches = ['foo.patch']\nchanged\n",
        encoding="utf-8",
    )
    mismatch = tree.run(verify_cmd(list_flag), stub)
    assert mismatch.returncode == 78, mismatch.stderr
    assert "does not match attestation" in mismatch.stderr

    (root / "easyconfigs/Foo-1.0.eb").write_text(
        "name = 'Foo'\neasyblock = 'EB_Foo'\npatches = ['foo.patch']\n",
        encoding="utf-8",
    )
    tampered = json.loads(result.stdout)
    tampered["input_attestation"]["proof"]["op"] = "tampered"
    bad = root / "bad.json"
    bad.write_text(json.dumps(tampered, indent=2) + "\n", encoding="utf-8")
    rejected = tree.run(verify_cmd(list_flag, bad), stub)
    expect(rejected, 1)
    assert "proof rejected" in rejected.stderr


def test_list_variable_does_not_conflict_with_the_recorded_list(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    root = tree.root
    easyconfig = prepare_attest(tree, "name = 'Foo'\neasyblock = 'EB_Foo'\n")
    (root / "easyblocks/eb_foo.py").write_text(
        "class EB_Foo(EasyBlock):\n    pass\n",
        encoding="utf-8",
    )
    stub = attest_vars(easyconfig)
    made = expect(tree.run(plan_args(root), stub), 0)
    plan_path = root / "plan.json"
    plan_path.write_bytes(made.stdout.encode("utf-8"))
    other = root / "other.txt"
    other.write_text("Bar-1.0.eb\n", encoding="utf-8")
    recorded = expect(
        tree.run(
            [
                "verify",
                "--site",
                str(root / "site.toml"),
                "--recorded-list",
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--from",
                str(plan_path),
            ],
            {**stub, "EB_PIPELINE_LIST": str(other)},
        ),
        0,
    )
    assert recorded.stdout.startswith("verified input record ")
    typed = tree.run(
        [
            "verify",
            "--site",
            str(root / "site.toml"),
            "--recorded-list",
            "--list",
            str(other),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--from",
            str(plan_path),
        ],
        stub,
    )
    expect(typed, 2)


def test_a_stale_record_temporary_does_not_block_attestation(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    easyconfig = prepare_attest(tree, "name = 'Foo'\n")
    stub = attest_vars(easyconfig)
    first = expect(tree.run(plan_args(tree.root), stub), 0)
    document = json.loads(first.stdout)
    sha = document["input_attestation"]["record_sha256"]
    record = tree.root / "log/inputs" / f"{sha}.json"
    record.unlink()
    (record.parent / f"{sha}.json.tmp").mkdir()
    second = expect(tree.run(plan_args(tree.root), stub), 0)
    assert second.stdout == first.stdout
    assert second.stderr == ""
    assert record.is_file()


def test_attestation_helper_signals_are_reported_as_signal_exits(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    easyconfig = prepare_attest(tree, "name = 'Foo'\n")
    write_exec(tree.root / "stubs/rfc9162-sidecar", "#!/bin/sh\nkill -TERM $$\n")
    stub = attest_vars(easyconfig)
    result = tree.run(plan_args(tree.root), stub)
    assert result.returncode == 143, result.stderr
    assert "exited 143" in result.stderr

    write_exec(tree.root / "stubs/rfc9162-sidecar", SIDECAR)
    write_exec(tree.root / "stubs/eb-stack", "#!/bin/sh\nkill -TERM $$\n")
    result = tree.run(plan_args(tree.root), stub)
    assert result.returncode == 143, result.stderr
    assert "exited 143" in result.stderr


def test_verify_without_the_feature_and_a_missing_proof(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    (tree.root / "site.toml").write_text(bare_site(tree.root), encoding="utf-8")
    (tree.root / "list.txt").write_text("Foo-1.0.eb\n", encoding="utf-8")
    planned = expect(tree.run(plan_args(tree.root)), 0)
    path = tree.root / "plan.json"
    path.write_bytes(planned.stdout.encode("utf-8"))
    off = tree.run(
        [
            "verify",
            "--site",
            str(tree.root / "site.toml"),
            "--list",
            str(tree.root / "list.txt"),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--from",
            str(path),
        ]
    )
    expect(off, 2)

    site = bare_site(tree.root) + (
        "\n[attest]\nenabled = true\n"
        f'log_dir = "{tree.root}/log"\n'
        f'key = "{tree.root}/key.pem"\n'
        'origin = "example.org/inputs"\n'
        'trusted = ["example.org/inputs+abcd+AAAA"]\n'
        f'easyconfigs = ["{tree.root}/easyconfigs"]\n'
    )
    (tree.root / "easyconfigs").mkdir()
    (tree.root / "key.pem").write_text("k\n", encoding="utf-8")
    (tree.root / "site.toml").write_text(site, encoding="utf-8")
    missing = tree.run(
        [
            "verify",
            "--site",
            str(tree.root / "site.toml"),
            "--list",
            str(tree.root / "list.txt"),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--from",
            str(path),
        ]
    )
    assert missing.returncode == 78, missing.stderr
    assert "has no input_attestation" in missing.stderr


def test_empty_image_digest_and_an_ambiguous_patch_are_refused(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    easyconfig = prepare_attest(tree, "easyblock = 'EB_Foo'\n", key="k\n")
    empty = tree.run(plan_args(tree.root), {"STUB_EASYCONFIG": easyconfig})
    assert empty.returncode == 78, empty.stderr
    assert "image_digest_env" in empty.stderr

    (tree.root / "easyconfigs/Foo-1.0.eb").write_text(
        "easyblock = 'EB_Foo'\npatches = ['foo.patch']\n",
        encoding="utf-8",
    )
    (tree.root / "easyconfigs/foo.patch").write_text("one\n", encoding="utf-8")
    (tree.root / "patches/foo.patch").write_text("two\n", encoding="utf-8")
    ambiguous = tree.run(
        plan_args(tree.root),
        {"STUB_EASYCONFIG": easyconfig, "EB_IMAGE_DIGEST": "sha256:abc"},
    )
    assert ambiguous.returncode == 78, ambiguous.stderr
    assert "more than one file" in ambiguous.stderr


def test_dry_run_does_not_append_and_a_real_run_stores_the_proof(tmp_path: Path) -> None:
    tree = AttestTree(tmp_path)
    root = tree.root
    easyconfig = prepare_attest(tree, "name = 'Foo'\nversion = '1.0'\n", key="k\n")
    (root / "easyblocks/configuremake.py").write_text(
        "class ConfigureMake(EasyBlock):\n    pass\n",
        encoding="utf-8",
    )
    stub = attest_vars(easyconfig)
    dry_plan = root / "dry-plan.json"
    dry = expect(
        tree.run(
            [
                "run",
                "--dry-run",
                "--plan-out",
                str(dry_plan),
                "--site",
                str(root / "site.toml"),
                "--list",
                str(root / "list.txt"),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--log-stamp",
                "20260101_000000",
            ],
            stub,
        ),
        0,
    )
    assert not (root / "sidecar.calls").exists()
    dry_doc = json.loads(dry_plan.read_text(encoding="utf-8"))
    assert "input_attestation" not in dry_doc
    assert dry.returncode == 0

    result_path = root / "result.json"
    run_plan = root / "run-plan.json"
    ran = expect(
        tree.run(
            [
                "run",
                "--plan-out",
                str(run_plan),
                "--site",
                str(root / "site.toml"),
                "--list",
                str(root / "list.txt"),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--log-stamp",
                "20260101_000000",
                "--result",
                str(result_path),
            ],
            stub,
        ),
        0,
    )
    doc = json.loads(result_path.read_text(encoding="utf-8"))
    assert isinstance(doc["input_attestation"]["record_sha256"], str)
    plan_doc = json.loads(run_plan.read_text(encoding="utf-8"))
    assert plan_doc["input_attestation"] == doc["input_attestation"]
    record = next((root / "log/inputs").iterdir()).read_text(encoding="utf-8")
    body = json.loads(record)
    assert body["easyblocks"][0]["class"] == "ConfigureMake"
    assert isinstance(body["easyblocks"][0]["path"], str)
    calls = (root / "ebstack.calls").read_text(encoding="utf-8")
    assert "recipe easyblock Foo" in calls
    assert ran.returncode == 0


@pytest.mark.skipif(
    not os.environ.get("RFC9162_SIDECAR"),
    reason="RFC9162_SIDECAR not set",
)
def test_real_sidecar_proof_still_verifies_after_a_later_snapshot(tmp_path: Path) -> None:
    sidecar = str(Path(os.environ["RFC9162_SIDECAR"]).resolve())
    tree = AttestTree(tmp_path)
    root = tree.root
    key = root / "real.pem"
    generated = subprocess.run(
        ["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(key)],
        check=False,
        capture_output=True,
    )
    assert generated.returncode == 0, generated.stderr
    pub = subprocess.run(
        ["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"],
        check=False,
        capture_output=True,
    )
    assert pub.returncode == 0, pub.stderr
    pk = pub.stdout[-32:]
    origin = "example.org/inputs"
    digest = hashlib.sha256(origin.encode("utf-8") + bytes([0x0A, 0x01]) + pk).digest()[:4]
    trusted = f"{origin}+{digest.hex()}+{base64.b64encode(bytes([0x01]) + pk).decode('ascii')}"
    (root / "easyconfigs").mkdir(parents=True, exist_ok=True)
    (root / "easyblocks").mkdir(parents=True, exist_ok=True)
    easyconfig = root / "easyconfigs/Foo-1.0.eb"
    easyconfig.write_text("easyblock = 'EB_Foo'\n", encoding="utf-8")
    (root / "easyblocks/eb_foo.py").write_text("class EB_Foo:\n    pass\n", encoding="utf-8")
    site = (
        f"{bare_site(root)}"
        "[attest]\n"
        "enabled = true\n"
        f'log_dir = "{root}/log"\n'
        f'key = "{key}"\n'
        'origin = "example.org/inputs"\n'
        f'trusted = ["{trusted}"]\n'
        f'bin = "{sidecar}"\n'
        f'easyconfigs = ["{root}/easyconfigs"]\n'
        f'easyblocks = ["{root}/easyblocks"]\n'
    )
    (root / "site.toml").write_text(site, encoding="utf-8")
    (root / "list.txt").write_text("Foo-1.0.eb\n", encoding="utf-8")
    stub = {"STUB_EASYCONFIG": str(easyconfig)}
    out = expect(tree.run(plan_args(root), stub), 0)
    plan_path = root / "plan.json"
    plan_path.write_bytes(out.stdout.encode("utf-8"))
    expect(tree.run(plan_args(root), stub), 0)
    verified = expect(
        tree.run(
            [
                "verify",
                "--site",
                str(root / "site.toml"),
                "--list",
                str(root / "list.txt"),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--from",
                str(plan_path),
            ],
            stub,
        ),
        0,
    )
    assert "verified input record " in verified.stdout


def _minimal_site(extra: str) -> str:
    return f"""schema_version = 1
kind = "site"

[site]
name = "demo-site"
stack_generation = "2026.06"

[scheduler]
kind = "local"

[[targets]]
name = "cpu"

[filesystems]
install_root = "/opt/site"
scratch = "/tmp/scratch"
build_path = "/tmp/build/{{target}}"
tmp = "/tmp/eb"
log_root = "/tmp/logs"
{extra}
"""


def test_closure_section_validation(tmp_path: Path) -> None:
    bad = tmp_path / "bad.toml"
    bad.write_text(
        _minimal_site(
            """
[closure]
enabled = true
format = "zip"
sign_key = "relative/key"
ledger_log = "/srv/ledger/2026.06.jsonl"
"""
        ),
        encoding="utf-8",
    )
    result = run_bin("eb-pipeline", ["check", "--site", bad])
    expect(result, 2)
    assert "closure.format" in result.stderr
    assert "closure.sign_key" in result.stderr
    assert "ledger_log, ledger_key and ledger_head" in result.stderr

    good = tmp_path / "good.toml"
    good.write_text(
        _minimal_site(
            """
[closure]
enabled = true
format = "tar.zst"
sign_key = "/etc/site/closure_ed25519"
allowed_signers = "/etc/site/allowed_signers"
ledger_log = "/srv/ledger/2026.06.jsonl"
ledger_key = "/etc/site/ledger.pem"
ledger_head = "/srv/heads/2026.06.json"
ledger_pubkey = "/etc/site/ledger.pub"
"""
        ),
        encoding="utf-8",
    )
    result = run_bin("eb-pipeline", ["check", "--site", good])
    expect(result, 0)
    assert "problem(s) in the site file" not in result.stderr


def test_closure_publish_and_verify_delegate(tmp_path: Path) -> None:
    log_dir = tmp_path / "calls"
    log_dir.mkdir()
    eb_local_log = log_dir / "eb-local.args"
    eb_stack_log = log_dir / "eb-stack.args"
    local_script = r"""#!/bin/sh
printf '%s\n' "$*" >> "@LOG@"
if [ "$1" = "closure" ] && [ "$2" = "export" ]; then
  out=""
  sign=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      -o|--output) out="$2"; shift 2 ;;
      --sign) sign="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'dummy-archive' > "$out"
  if [ -n "$sign" ]; then
    printf 'dummy-sig' > "$out.sig"
  fi
  printf '{"schema_version":1,"kind":"closure-export","closure_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","archive_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","source_prefix":"/opt/site","target":"x86_64/amd/zen4","format":"zst","modules":["demo/1.0"]}\n'
  exit 0
fi
if [ "$1" = "closure" ] && [ "$2" = "verify" ]; then
  printf '{"schema_version":1,"kind":"closure-verify","ok":true,"sig_verified":true,"ledger_verified":true}\n'
  exit 0
fi
exit 2
""".replace("@LOG@", eb_local_log.as_posix())
    stack_script = r"""#!/bin/sh
printf '%s\n' "$*" >> "@LOG@"
if [ "$1" = "ledger" ] && [ "$2" = "append" ]; then
  printf 'appended record 7 id deadbeef; head size 8 root cafebabe\n'
  exit 0
fi
if [ "$1" = "ledger" ] && [ "$2" = "prove" ]; then
  out=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) out="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '{"schema_version":1,"kind":"eb-stack-ledger-proof","index":7}\n' > "$out"
  printf 'wrote inclusion proof for record 7\n'
  exit 0
fi
exit 2
""".replace("@LOG@", eb_stack_log.as_posix())
    stub_local = write_exec(tmp_path / "stub-eb-local", local_script)
    stub_stack = write_exec(tmp_path / "stub-eb-stack", stack_script)
    sign_key = tmp_path / "closure_ed25519"
    allowed = tmp_path / "allowed_signers"
    ledger_log = tmp_path / "ledger.jsonl"
    ledger_key = tmp_path / "ledger.pem"
    ledger_head = tmp_path / "head.json"
    ledger_pub = tmp_path / "ledger.pub"
    for path in (sign_key, allowed, ledger_key, ledger_pub):
        path.write_text("dummy\n", encoding="utf-8")
    site = tmp_path / "site.toml"
    site.write_text(
        _minimal_site(
            f"""
[site.tools.eb_local]
bin = "{stub_local}"

[site.tools.eb_stack]
bin = "{stub_stack}"

[closure]
enabled = true
format = "tar.zst"
sign_key = "{sign_key}"
allowed_signers = "{allowed}"
ledger_log = "{ledger_log}"
ledger_key = "{ledger_key}"
ledger_head = "{ledger_head}"
ledger_pubkey = "{ledger_pub}"
"""
        ),
        encoding="utf-8",
    )
    archive = tmp_path / "demo.tar.zst"
    published = expect(
        run_bin(
            "eb-pipeline",
            [
                "closure",
                "publish",
                "--site",
                site,
                "--out",
                archive,
                "--json",
                "demo/1.0",
            ],
        ),
        0,
    )
    receipt = json.loads(published.stdout)
    assert receipt["kind"] == "pipeline-closure-publish"
    assert receipt["closure_id"] == "a" * 64
    assert receipt["ledger_index"] == 7
    assert Path(f"{archive}.sig").is_file()
    assert Path(f"{archive}.ledger-proof.json").is_file()

    verified = expect(
        run_bin(
            "eb-pipeline",
            ["closure", "verify", "--site", site, "--json", archive],
        ),
        0,
    )
    ver_doc = json.loads(verified.stdout)
    assert ver_doc["ok"] is True
    assert ver_doc["sig_verified"] is True
    assert ver_doc["ledger_verified"] is True
    local_calls = eb_local_log.read_text(encoding="utf-8")
    assert "--allowed-signers" in local_calls
    assert "--ledger-proof" in local_calls
    assert "--ledger-pubkey" in local_calls
    stack_calls = eb_stack_log.read_text(encoding="utf-8")
    assert "ledger append" in stack_calls
    assert "ledger prove" in stack_calls

    before_local = local_calls
    stripped = tmp_path / "no-sig.tar.zst"
    stripped.write_bytes(b"dummy")
    missing_sig = run_bin(
        "eb-pipeline",
        ["closure", "verify", "--site", site, stripped],
    )
    assert missing_sig.returncode == 78, missing_sig.stderr
    assert "missing while allowed_signers" in missing_sig.stderr
    Path(f"{stripped}.sig").write_bytes(b"dummy-sig")
    missing_proof = run_bin(
        "eb-pipeline",
        ["closure", "verify", "--site", site, stripped],
    )
    assert missing_proof.returncode == 78, missing_proof.stderr
    assert "missing while ledger_pubkey" in missing_proof.stderr
    assert eb_local_log.read_text(encoding="utf-8") == before_local


def test_closure_publish_refuses_when_disabled_or_invalid_format(tmp_path: Path) -> None:
    disabled = tmp_path / "disabled.toml"
    disabled.write_text(_minimal_site(""), encoding="utf-8")
    archive = tmp_path / "demo.tar.zst"
    refused = run_bin(
        "eb-pipeline",
        ["closure", "publish", "--site", disabled, "--out", archive, "demo/1.0"],
    )
    expect(refused, 78)
    assert "closure publish requires [closure] enabled = true" in refused.stderr

    enabled = tmp_path / "enabled.toml"
    enabled.write_text(_minimal_site("\n[closure]\nenabled = true\n"), encoding="utf-8")
    bad_fmt = run_bin(
        "eb-pipeline",
        [
            "closure",
            "publish",
            "--site",
            enabled,
            "--out",
            archive,
            "--format",
            "zip",
            "demo/1.0",
        ],
    )
    expect(bad_fmt, 2)
    assert "closure format `zip`" in bad_fmt.stderr


def test_generated_cli_assets_include_the_audit_subcommand(tmp_path: Path) -> None:
    completions = tmp_path / "completions"
    for shell, filename in (
        ("bash", "eb-pipeline.bash"),
        ("zsh", "_eb-pipeline"),
        ("fish", "eb-pipeline.fish"),
    ):
        expect(
            run_bin(
                "eb-pipeline",
                ["completions", "--shell", shell, "--out-dir", completions],
            ),
            0,
        )
        script = (completions / filename).read_text(encoding="utf-8")
        for subcommand in ("audit", "watch", "verify", "closure"):
            assert subcommand in script, f"{shell} missing {subcommand}"

    bad_shell = run_bin(
        "eb-pipeline",
        ["completions", "--shell", "pwsh", "--out-dir", completions],
    )
    expect(bad_shell, 2)
    assert "invalid value `pwsh` for --shell" in bad_shell.stderr

    man = tmp_path / "man"
    expect(run_bin("eb-pipeline", ["man", "--out-dir", man]), 0)
    page = (man / "eb-pipeline.1").read_text(encoding="utf-8")
    for subcommand in ("audit", "watch", "verify", "closure"):
        assert subcommand in page, f"man page missing {subcommand}"


def test_completions_and_man_refuse_to_follow_output_symlinks(tmp_path: Path) -> None:
    victim = tmp_path / "victim"
    victim.write_text("sentinel\n", encoding="utf-8")
    completions = tmp_path / "completions"
    completions.mkdir()
    (completions / "eb-pipeline.bash").symlink_to(victim)
    result = run_bin(
        "eb-pipeline",
        ["completions", "--shell", "bash", "--out-dir", completions],
    )
    assert result.returncode != 0, result.stderr
    assert "cannot write" in result.stderr
    assert victim.read_text(encoding="utf-8") == "sentinel\n"

    man_victim = tmp_path / "victim.1"
    man_victim.write_text("sentinel\n", encoding="utf-8")
    man = tmp_path / "man"
    man.mkdir()
    (man / "eb-pipeline.1").symlink_to(man_victim)
    result = run_bin("eb-pipeline", ["man", "--out-dir", man])
    assert result.returncode != 0, result.stderr
    assert "cannot write" in result.stderr
    assert man_victim.read_text(encoding="utf-8") == "sentinel\n"


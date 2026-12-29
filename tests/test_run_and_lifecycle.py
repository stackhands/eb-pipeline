"""Black-box CLI contracts for eb-pipeline run, run-batch, resume, lifecycle,
summary, status, metrics, notify, sbom, offline bundles, output destinations,
stdout/stderr write errors, and advisory locks.

Ports the full behavioral contracts of:
- tests/run_stubs.rs
- tests/resume_run.rs
- tests/summary.rs
- tests/status.rs
- tests/metrics.rs
- tests/notify.rs
- tests/sbom.rs
- tests/offline_bundle.rs
- tests/output_destinations.rs
- tests/stdout_write_errors.rs
- tests/lock_holder.rs
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import math
import os
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import time
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import pytest

from helpers import (
    JOB_DIR_SRUN,
    REPO_ROOT,
    STAMP,
    LockHolder,
    ReadyFifo,
    SiteFixture,
    bin_path,
    clean_env,
    closed_stdout_fd,
    eessi_vars,
    hold_lock,
    run_bin,
    write_exec,
)

# =============================================================================
# Shared constants and utility helpers
# =============================================================================

PHASES: tuple[str, ...] = (
    "preflight",
    "licences",
    "shard",
    "sources",
    "admission",
    "build",
    "checks",
    "verification",
    "caches",
    "inventory",
    "logs",
)

RUN_LIST = "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\n"
SUMMARY_LIST = RUN_LIST
SINGLE_LIST = "Foo-1.0-foss-2025a.eb\n"

_RFC3339_RE = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|z|[+-]\d{2}:\d{2})$"
)


def _parse_rfc3339_seconds(text: str) -> float:
    m = _RFC3339_RE.match(text)
    assert m is not None, f"not RFC 3339: {text!r}"
    year, month, day, hour, minute, sec, frac, tz = m.groups()
    if tz in ("Z", "z"):
        offset = timezone.utc
    else:
        sign = 1 if tz[0] == "+" else -1
        oh, om = int(tz[1:3]), int(tz[4:6])
        offset = timezone(timedelta(seconds=sign * (oh * 3600 + om * 60)))
    dt = datetime(
        int(year), int(month), int(day), int(hour), int(minute), int(sec), tzinfo=offset
    )
    epoch_sec = int(dt.timestamp())
    frac_ns = int((frac or "").ljust(9, "0")[:9])
    return float(epoch_sec) + float(frac_ns) / 1_000_000_000.0


def _workspace_key(repo: str) -> str:
    if "_" not in repo and "%" not in repo:
        key = "".join(
            c if (c.isascii() and (c.isalnum() or c in ".-")) else "_" for c in repo
        )
        if not key or all(c in "_." for c in key):
            return "repository"
        return key
    out: list[str] = []
    for b in repo.encode("utf-8"):
        c = chr(b)
        if b < 128 and (c.isalnum() or c in "-."):
            out.append(c)
        else:
            out.append(f"%{b:02X}")
    return "".join(out)


def _sample_prom(text: str, family: str) -> float:
    prefix = f"{family}{{"
    for line in text.splitlines():
        if line.startswith(prefix):
            return float(line.split()[-1])
    raise AssertionError(f"no sample for {family} in:\n{text}")


def _named(obj: dict[str, Any], key: str, field: str, name: str) -> dict[str, Any]:
    for item in obj[key]:
        if item.get(field) == name:
            return item
    raise AssertionError(f"no {name!r} in {key}: {obj}")


def _result_phase(res: dict[str, Any], name: str) -> dict[str, Any]:
    for phase in res["phases"]:
        if phase["name"] == name:
            return phase
    raise AssertionError(f"no phase {name!r} in {res}")


def _phase_status(res: dict[str, Any], name: str) -> str:
    return str(_result_phase(res, name)["status"])


def _kill_and_reap(proc: subprocess.Popen[Any]) -> None:
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=5.0)
    except subprocess.TimeoutExpired:
        pass


def _wait_until_lock_fd(
    proc: subprocess.Popen[Any], lock_path: Path, *, timeout: float = 20.0
) -> None:
    """Wait until the exec'd eb-pipeline child has lock_path open in /proc/<pid>/fd."""
    binary = os.path.realpath(bin_path("eb-pipeline"))
    target = os.path.realpath(lock_path)
    exe_link = f"/proc/{proc.pid}/exe"
    fds_dir = f"/proc/{proc.pid}/fd"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            exec_done = os.readlink(exe_link) == binary
        except OSError:
            exec_done = False
        if exec_done:
            try:
                entries = os.listdir(fds_dir)
            except OSError:
                entries = []
            for entry in entries:
                try:
                    if os.readlink(f"{fds_dir}/{entry}") == target:
                        return
                except OSError:
                    continue
        if proc.poll() is not None:
            raise AssertionError(
                f"the run ended (rc={proc.returncode}) before it opened {lock_path}"
            )
        time.sleep(0.005)
    _kill_and_reap(proc)
    raise AssertionError(f"timed out waiting for child to open {lock_path}")


def _output_alias(original: Path, kind: str) -> Path:
    if kind == "lexical":
        return original
    if kind == "canonical":
        alias = original.with_suffix(".symlink")
        os.symlink(original, alias)
        return alias
    if kind == "hard-link":
        alias = original.with_suffix(".hardlink")
        os.link(original, alias)
        return alias
    raise AssertionError(f"unknown alias kind: {kind}")


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# =============================================================================
# Section 1: eb-pipeline run against stub tools (ports tests/run_stubs.rs)
# =============================================================================

RUN_EB_STACK = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-stack 0.7.4"; exit 0;; esac
[ "$1" = stack ] || exit 64
sub="$2"; shift 2
echo "$sub $*" >> "$D/eb-stack.calls"
case "$sub" in
  oom)
    plan=""; node=""
    while [ $# -gt 0 ]; do
      [ "$1" = --easystack ] && plan="$2"
      [ "$1" = --node ] && node="$2"
      shift
    done
    cp "$plan" "$D/oom-plan.yml"
    echo "$node" > "$D/oom.node"
    [ -n "${STUB_OOM_EXIT:-}" ] && exit "$STUB_OOM_EXIT"
    [ -n "${STUB_OOM_OUTPUT:-}" ] && { printf '%s\n' "$STUB_OOM_OUTPUT"; exit 0; }
    echo "oom=${STUB_OOM_COUNT:-0} fits=0 builds=2 nodes=1"
    exit 0;;
  admit)
    n=$(cat "$D/admit.count" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$D/admit.count"
    if [ -n "${STUB_ADMIT_FAIL_EXIT:-}" ] && [ "$n" -le "${STUB_ADMIT_FAIL_UNTIL:-1000}" ]; then
      echo "srun: error: Unable to create step for job 1: Job/step already completing or completed" >&2
      [ -n "${STUB_ADMIT_FAIL_JSON:-}" ] && printf '%s\n' "$STUB_ADMIT_FAIL_JSON"
      exit "$STUB_ADMIT_FAIL_EXIT"
    fi
    ok="${STUB_ADMIT_OK_AT:-1}"
    if [ "$ok" -gt 0 ] && [ "$n" -ge "$ok" ]; then
      res=""; job=""
      while [ $# -gt 0 ]; do
        case "$1" in --reservations) res="$2";; --job) job="$2";; esac
        shift
      done
      if [ -d "$res" ]; then
        if [ -e "$res/$job.json" ]; then echo held >> "$D/admit.saw"; else echo free >> "$D/admit.saw"; fi
        ph=""; [ -n "${STUB_ADMIT_PHASE:-}" ] && ph=",\"phase\":\"$STUB_ADMIT_PHASE\""
        echo "{\"job\":\"$job\",\"footprint\":1,\"ts\":\"2026-01-01T00:00:00Z\"$ph}" > "$res/$job.json"
        [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
      fi
      echo "{\"admitted\":true,\"attempt\":$n}"; exit 0
    fi
    echo "{\"admitted\":false,\"attempt\":$n}"
    [ -n "${STUB_ADMIT_TRAILER:-}" ] && printf '%s\n' "$STUB_ADMIT_TRAILER"
    exit 78;;
  shard)
    echo "${EASYBUILD_FILTER_DEPS:-}" > "$D/shard.filterdeps"
    case "${STUB_SHARD:-ok}" in unsharded) exit 3;; fail) exit 1;; esac
    [ -n "${STUB_SHARD_EXIT:-}" ] && exit "$STUB_SHARD_EXIT"
    out=""; bl=""
    while [ $# -gt 0 ]; do
      [ "$1" = --out-dir ] && out="$2"
      [ "$1" = --build-list ] && bl="$2"
      if [ "$1" = --installed-modules-dir ] && [ ! -d "$2" ]; then
        echo "error: --installed-modules-dir $2: No such file or directory (os error 2)" >&2; exit 2
      fi
      shift
    done
    mkdir -p "$out"
    if [ -n "$bl" ]; then echo "$bl" > "$D/shard.listpath"; cat "$bl" > "$D/shard.listtext" 2>/dev/null; fi
    if [ "${STUB_SHARD:-ok}" = fromlist ]; then
      : > "$out/shard-01.list"; : > "$out/shard-02.list"; i=0
      while IFS= read -r l; do
        i=$((i+1)); echo "$l" >> "$out/shard-0$(( (i-1) % 2 + 1 )).list"
      done < "$bl"
      echo '{"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
      exit 0
    fi
    printf 'Foo-1.0-foss-2025a.eb\n' > "$out/shard-01.list"
    printf 'Bar-2.0-foss-2025a.eb\n' > "$out/shard-02.list"
    if [ "${STUB_SHARD:-ok}" = cpu ]; then
      printf 'Pre-1.0-foss-2025a.eb\n' > "$out/cpu.list"
      echo '{"cpu_prerequisites":{"file":"cpu.list","inode_footprint":5},"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
      exit 0
    fi
    echo '{"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
    exit 0;;
esac
exit 64
"""

RUN_EB = r"""#!/bin/sh
D="${STUB_DIR:?}"
case " $* " in *" --missing-modules "*)
  echo "$*" >> "$D/eb.probes"
  if [ -f "$D/probe.txt" ]; then
    cat "$D/probe.txt"
    exit 0
  fi
  if [ -n "${STUB_EB_MISSING:-}" ]; then
    list=$(echo "$STUB_EB_MISSING" | tr , ' '); [ "$list" = none ] && list=
  else
    list=; for a in "$@"; do case "$a" in *.eb) list="$list $a";; esac; done
  fi
  echo "== found missing modules"
  for f in $list; do echo " * ${f%.eb} ($f)"; done
  exit 0;;
esac
ec="$1"; stem="${ec%.eb}"
echo "$*" >> "$D/eb.calls"
case " $* " in *" --fetch "*) kind=fetch;; *) kind=build;; esac
env | grep '^EB_PIPELINE_\|^EASYBUILD_\|^ROUTE_' | sort > "$D/env.$kind.$stem"
if [ -n "${STUB_EB_PIPELINE:-}" ]; then
  (cd / && "$STUB_EB_PIPELINE" targets) > "$D/targets.$stem" 2>&1 || exit 1
fi
if [ -n "${STUB_EB_DESCENDANT:-}" ]; then
  "$D/descendant" &
  pid=$!
  echo "$pid" > "$D/descendant.pid"
  echo started > "$D/started"
  wait "$pid"
  exit 0
fi
if [ -n "${STUB_EB_DELAY:-}" ]; then sleep "$STUB_EB_DELAY"; fi
if [ -n "${STUB_EB_SLEEP:-}" ]; then
  echo started > "$D/started"
  [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
  trap 'echo term > "$D/termed"; kill $pid 2>/dev/null; exit 0' TERM
  i=0
  while [ -d "$D" ] && [ $i -lt 300 ]; do
    sleep 0.1 &
    pid=$!
    wait $pid
    i=$((i + 1))
  done
  exit 0
fi
if [ "$kind" = fetch ] && [ -n "${STUB_EB_DOWNLOAD:-}" ]; then
  first="${EASYBUILD_SOURCEPATH%%:*}"
  echo "$first" > "$D/fetch.first.$stem"
  mkdir -p "$first/s"
  echo downloaded > "$first/s/$stem.tar.gz"
fi
case ",${STUB_EB_FAIL:-}," in *",$stem,"*) echo "ERROR: $stem failed"; exit 1;; esac
if [ "$kind" = build ] && [ -n "${STUB_EB_INSTALLS:-}" ]; then
  mkdir -p "$(dirname "$D/install/modules/all/$STUB_EB_INSTALLS")"
  echo '-- module' > "$D/install/modules/all/$STUB_EB_INSTALLS"
fi
[ "$kind" = build ] && exit "${STUB_EB_CODE:-0}"
exit 0
"""

RUN_ROUTE = r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/route.calls"
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
"""

RUN_KEEP_LOGS_PROBES = r"""case "$1" in
  --version) echo "eb-keep-logs 0.2.0"; exit 0;;
  -h|--help)
    echo "${TZ:-unset}" >> "$STUB_DIR/keeplogs.help"
    case "${STUB_KEEP_LOGS_HELP:-lock}" in
      lock) echo "  eb-keep-logs rotate ROOT --compress-after DAYS [--delete-after DAYS] [--lock-timeout SECONDS]";;
      none) echo "  eb-keep-logs rotate ROOT --compress-after DAYS [--delete-after DAYS]";;
      *) exit 1;;
    esac
    exit 0;;
esac
if [ "${STUB_KEEP_LOGS_HELP:-lock}" = none ]; then
  for a in "$@"; do
    case "$a" in --lock-timeout*) echo "eb-keep-logs: unknown option $a" >&2; exit 2;; esac
  done
fi
"""

RUN_KEEP_LOGS_BODY = r"""D="${STUB_DIR:?}"
echo "$*" >> "$D/keeplogs.calls"
exit 0
"""

RUN_STAGED = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-staged-rebuild 1.4.0"; exit 0;; esac
echo "$*" >> "$D/staged.calls"
id=""; root=""; sw=""; wait=""; prev=""
for a in "$@"; do
  case "$prev" in
    --run-id) id="$a";; --state-root) root="$a";; --software) sw="$a";; --lock-timeout) wait="$a";;
  esac
  prev="$a"
done
if [ -n "${STUB_STAGED_LOCKS:-}" ]; then
  root="${root:-${EB_STAGED_REBUILD_STATE_ROOT:-$(dirname "$sw")/.eb-staged-rebuild}}"
  lock="${STUB_STAGED_LOCK:-$root/.lock}"
  [ -n "${STUB_STAGED_LOCK:-}" ] && wait=0
  mkdir -p "$(dirname "$lock")"
  exec 9>>"$lock"
  case "$wait" in
    "") flock -w 30 9 || { echo "stub: no --lock-timeout, gave up after 30 s" >&2; exit 99; } ;;
    0) flock -n 9 ;;
    *) flock -w "$wait" 9 ;;
  esac || { echo "eb-staged-rebuild: another eb-staged-rebuild holds the lock at $lock" >&2; exit 2; }
fi
if grep -qxF -- "$id" "$D/staged.runs" 2>/dev/null; then
  echo "run $id already exists; resume it or choose another --run-id" >&2; exit 2
fi
echo "$id" >> "$D/staged.runs"
exit "${STUB_STAGED_CODE:-0}"
"""

RUN_LMOD_STUB = r"""shift
echo "$*" >> "$STUB_DIR/module.calls"
if [ "$*" = "load Missing/1.0" ]; then echo '{"_mlstatus":false}'; exit 1; fi
echo '{"alias":{},"shellFunc":{},"env":{},"unset":{},"_mlstatus":true}'
"""

RUN_ADMISSION = """
[admission]
quota_json = "/opt/q.json"
reservations = "/scratch/res"
default_footprint = 500
attempts = 3
wait_seconds = 0
max_wait_seconds = 0
"""

RUN_MODULE_INIT = r"""#!/bin/sh
shift
case "$1" in
  purge) echo '{"env":{},"unset":["EASYBUILD_FILTER_DEPS"],"_mlstatus":true}' ;;
  load)
    echo "$2" >> "$STUB_DIR/module.loads"
    if [ "$2" = EESSI-extend ]; then
      echo '{"env":{"EASYBUILD_FILTER_DEPS":"M4,Bison"},"unset":{},"_mlstatus":true}'
    else
      echo '{"env":{},"unset":{},"_mlstatus":true}'
    fi ;;
esac
"""

RUN_ROTATE = "[logs.rotate]\ncompress_after_days = 3\n"

RUN_ROTATE_EXITS = r"""echo "$*" >> "$STUB_DIR/keeplogs.calls"
[ "$1" = rotate ] || exit 0
echo "eb-keep-logs: another rotate holds the lock $2/.eb-keep-logs-rotate.lock; gave up after 0 s (--lock-timeout)" >&2
exit "${STUB_ROTATE_EXIT:?}"
"""

RUN_ROTATE_LOCKS = r"""echo "$*" >> "$STUB_DIR/keeplogs.calls"
[ "$1" = rotate ] || exit 0
root="$2"; wait=600; prev=""
for a in "$@"; do [ "$prev" = --lock-timeout ] && wait="$a"; prev="$a"; done
exec 9>>"$root/.eb-keep-logs-rotate.lock"
flock -w "$wait" -E 75 9 || {
  echo "eb-keep-logs: another rotate holds the lock $root/.eb-keep-logs-rotate.lock; gave up after $wait s (--lock-timeout)" >&2
  exit 75
}
"""

RUN_SRUN = r"""#!/bin/sh
while [ $# -gt 0 ]; do case $1 in -*) shift ;; *) break ;; esac; done
SLURM_JOB_ID=${STUB_JOB_ID:-4242} SLURM_JOB_USER=${STUB_JOB_USER-alice} exec "$@"
"""

RUN_ROUTE_SITE = """[targets.route]
kind = "command"
command = "{R}/route --label x"
args = ["--runtime", "{runtime_root}", "--rw", "{shares_rw}", "--tag", "{target}-{phase}"]
runtime_root = "{R}/rt"
shares_rw = ["{phase_dir}"]
receipt_digest_env = "STUB_DIGEST"
{PHASES}
[targets.route.env]
ROUTE_MARK = "{phase_dir}"
"""

RUN_CHECK = r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/check.calls"
env | grep '^EB_PIPELINE_CHECK_' | sort > "$D/check.env"
if [ -n "${STUB_CHECK_SLEEP:-}" ]; then
  echo started > "$D/check.started"
  [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
  i=0
  while [ -d "$D" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
fi
exit "${STUB_CHECK_CODE:-0}"
"""

RUN_CACHE_STUB = '#!/bin/sh\necho called >> "${STUB_DIR:?}/cache.calls"\nexit 0\n'


def _keep_logs_script(body: str) -> str:
    return f"#!/bin/sh\n{RUN_KEEP_LOGS_PROBES}{body}"


@dataclass
class RunOut:
    code: int
    stdout: bytes
    stderr: str
    result: dict[str, Any] | None


@dataclass
class RunEnv:
    root: Path
    site: Path
    stubs: Path

    @classmethod
    def create(cls, root: Path, extra_site: str = "") -> RunEnv:
        root.mkdir(parents=True, exist_ok=True)
        stubs = root / "stubs"
        stubs.mkdir(parents=True, exist_ok=True)
        for name, script in (
            ("eb-stack", RUN_EB_STACK),
            ("eb", RUN_EB),
            ("route", RUN_ROUTE),
            ("eb-keep-logs", _keep_logs_script(RUN_KEEP_LOGS_BODY)),
            ("eb-staged-rebuild", RUN_STAGED),
        ):
            write_exec(stubs / name, script)
        r = str(root)
        s = str(stubs)
        site_text = f"""
schema_version = 1
kind = "site"
[site]
name = "t"
[site.tools.eb_stack]
bin = "{s}/eb-stack"
min_version = "0.7.0"
[site.tools.eb_keep_logs]
bin = "{s}/eb-keep-logs"
min_version = "0.2"
[site.tools.eb_staged_rebuild]
bin = "{s}/eb-staged-rebuild"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{r}/scratch"
tmp = "{r}/tmp"
build_path = "{r}/build"
install_root = "{r}/install"
log_root = "{r}/logs"
[modules]
init = []
[logs]
keep_failed = true
{extra_site}
"""
        site_path = root / "site.toml"
        site_path.write_text(site_text, encoding="utf-8")
        return cls(root=root, site=site_path, stubs=stubs)

    def calls(self, name: str) -> list[str]:
        p = self.root / name
        if not p.exists():
            return []
        return p.read_text(encoding="utf-8").splitlines()

    def file_text(self, name: str) -> str:
        p = self.root / name
        return p.read_text(encoding="utf-8") if p.exists() else ""

    def install_module(self, rel: str) -> None:
        p = self.root / "install" / "modules" / "all" / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("-- module\n", encoding="utf-8")

    def rooted(self) -> str:
        r = str(self.root)
        text = self.site.read_text(encoding="utf-8").replace("@ROOT@", r)
        self.site.write_text(text, encoding="utf-8")
        return r

    def use_eb_stack_from_path(self) -> None:
        configured = (
            f'[site.tools.eb_stack]\nbin = "{self.stubs}/eb-stack"\n'
            'min_version = "0.7.0"\n'
        )
        text = self.site.read_text(encoding="utf-8").replace(configured, "")
        self.site.write_text(text, encoding="utf-8")

    def with_modules(self, checks: str, modules: Sequence[str]) -> None:
        path = self.root / "lmod"
        write_exec(path, f"#!/bin/sh\n{checks}\n{RUN_LMOD_STUB}")
        mod_list = ", ".join(json.dumps(m) for m in modules)
        replacement = (
            f"[modules]\nlmod_cmd = {json.dumps(str(path))}\ninit = [{mod_list}]"
        )
        text = self.site.read_text(encoding="utf-8").replace(
            "[modules]\ninit = []", replacement
        )
        self.site.write_text(text, encoding="utf-8")

    def with_cpu_target(self, frag: str) -> None:
        text = self.site.read_text(encoding="utf-8").replace(
            'name = "cpu"', f'name = "cpu"\n{frag}'
        )
        self.site.write_text(text, encoding="utf-8")

    def with_job_dirs(self) -> Path:
        srun = write_exec(self.stubs / "srun", RUN_SRUN)
        r = str(self.root)
        text = (
            self.site.read_text(encoding="utf-8")
            .replace('kind = "local"', f'kind = "slurm"\nlaunch = "{srun}"')
            .replace(
                f'tmp = "{r}/tmp"',
                f'job_dir = "{r}/local/{{user}}.{{job}}"\ntmp = "{{job_dir}}/tmp"',
            )
            .replace(
                f'build_path = "{r}/build"',
                'build_path = "{job_dir}/build"',
            )
        )
        self.site.write_text(text, encoding="utf-8")
        return self.root / "local"

    def reservations_here(self, lock_kind: str) -> Path:
        res = self.root / "res"
        res.mkdir(exist_ok=True)
        text = self.site.read_text(encoding="utf-8").replace(
            'reservations = "/scratch/res"',
            f'reservations = "{res}"\nlock = "{self.root / "admission.lock"}"\n'
            f'lock_kind = "{lock_kind}"',
        )
        self.site.write_text(text, encoding="utf-8")
        return res / "12345.json"

    def route_env(self, phases: str = "") -> None:
        frag = RUN_ROUTE_SITE.replace("{R}", str(self.stubs)).replace(
            "{PHASES}", phases
        )
        self.with_cpu_target(frag)
        text = (
            self.site.read_text(encoding="utf-8")
            + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n[sources]\n'
        )
        self.site.write_text(text, encoding="utf-8")

    def with_licences(self) -> None:
        apply_bin = write_exec(
            self.stubs / "licence-apply",
            '#!/bin/sh\n'
            'echo "${EB_PIPELINE_EASYCONFIG} status=${EB_PIPELINE_LINE_STATUS} '
            'exit=${EB_PIPELINE_LINE_EXIT} group=${EB_PIPELINE_LICENCE_GROUP:-none} '
            'options=${EB_PIPELINE_LINE_OPTIONS}" >> "$STUB_DIR/apply.calls"\n'
            'exit "${STUB_APPLY_CODE:-0}"\n',
        )
        text = self.site.read_text(encoding="utf-8")
        licences = (
            f'[licences]\napply = "{apply_bin}"\nexempt = ["Exempt"]\n'
            '[licences.groups]\nVASP6 = "vasp6"\n'
            '[licences.below_version]\nVASP6 = "6.6.0"\n'
            '[licences.required]\nsoftware = ["VASP6", "Exempt"]\n'
        )
        self.site.write_text(f"{text}\n{licences}", encoding="utf-8")

    def staging_entries(self) -> list[str]:
        staging = self.root / "src" / "cpu" / ".eb-pipeline-staging"
        if not staging.is_dir():
            return []
        return sorted(p.name for p in staging.iterdir())

    def rotations(self) -> list[str]:
        return [c for c in self.calls("keeplogs.calls") if c.startswith("rotate ")]

    def driver_named(
        self,
        name: str,
        list_text: str,
        vars_map: Mapping[str, str | None] | None = None,
        extra: Sequence[str] = (),
        *,
        closed_stdout: bool = False,
        umask_octal: str | None = None,
    ) -> subprocess.Popen[bytes]:
        list_path = self.root / name
        list_path.write_text(list_text, encoding="utf-8")
        path_val = f"{self.stubs}:{os.environ.get('PATH', '')}"
        cmd = [
            str(bin_path("eb-pipeline")),
            "run",
            "--site",
            str(self.site),
            "--list",
            str(list_path),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "r1",
        ]
        if "--log-stamp" not in extra:
            cmd.extend(["--log-stamp", STAMP])
        cmd.extend(["--result", str(self.root / "result.json"), *extra])
        env_extra: dict[str, str | None] = {
            "PATH": path_val,
            "STUB_DIR": str(self.root),
            "SLURM_JOB_ID": "12345",
            "EB_STAGED_REBUILD_STATE_ROOT": None,
        }
        if vars_map:
            env_extra.update(vars_map)
        proc_env = clean_env(env_extra, strip_eessi=True, strip_pipeline_vars=True)
        popen_kwargs: dict[str, Any] = {
            "env": proc_env,
            "stdin": subprocess.DEVNULL,
            "stderr": subprocess.PIPE,
        }
        if umask_octal is not None:
            popen_kwargs["umask"] = int(umask_octal, 8)
        if closed_stdout:
            w_fd = closed_stdout_fd()
            try:
                return subprocess.Popen(cmd, stdout=w_fd, **popen_kwargs)
            finally:
                os.close(w_fd)
        return subprocess.Popen(cmd, stdout=subprocess.PIPE, **popen_kwargs)

    def driver(
        self,
        list_text: str,
        vars_map: Mapping[str, str | None] | None = None,
        extra: Sequence[str] = (),
        *,
        closed_stdout: bool = False,
        umask_octal: str | None = None,
    ) -> subprocess.Popen[bytes]:
        return self.driver_named(
            "list.txt",
            list_text,
            vars_map=vars_map,
            extra=extra,
            closed_stdout=closed_stdout,
            umask_octal=umask_octal,
        )

    def finish(self, proc: subprocess.Popen[bytes], *, timeout: float = 30.0) -> RunOut:
        try:
            stdout_b, stderr_b = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            _kill_and_reap(proc)
            raise
        result_path = self.root / "result.json"
        result: dict[str, Any] | None = None
        if result_path.is_file():
            result = json.loads(result_path.read_text(encoding="utf-8"))
        return RunOut(
            code=proc.returncode if proc.returncode is not None else -1,
            stdout=stdout_b or b"",
            stderr=(stderr_b or b"").decode("utf-8", errors="replace"),
            result=result,
        )

    def go(
        self,
        list_text: str,
        vars_map: Mapping[str, str | None] | None = None,
        extra: Sequence[str] = (),
    ) -> RunOut:
        return self.finish(self.driver(list_text, vars_map=vars_map, extra=extra))


def _setup_sources(root: Path) -> RunEnv:
    env = RunEnv.create(root, "[sources]\n")
    r = str(env.root)
    text = env.site.read_text(encoding="utf-8").replace(
        f'log_root = "{r}/logs"',
        f'log_root = "{r}/logs"\nsource_paths = ["{r}/src/{{target}}", "{r}/shared"]',
    )
    env.site.write_text(text, encoding="utf-8")
    return env


def _setup_check(root: Path, extra: str) -> RunEnv:
    env = RunEnv.create(root, extra)
    chk = write_exec(env.stubs / "check", RUN_CHECK)
    text = env.site.read_text(encoding="utf-8").replace("CHECKBIN", str(chk))
    env.site.write_text(text, encoding="utf-8")
    return env


def _historical_dry_run(env: RunEnv) -> str:
    root = str(env.root)
    keep_logs = str(env.stubs / "eb-keep-logs")
    return (
        f"[preflight] {keep_logs} --version\n"
        "# [licences] not configured\n"
        "# [shard] not configured\n"
        "# [sources] not configured\n"
        "# [admission] not configured\n"
        f"[build] eb Foo-1.0-foss-2025a.eb --tmp-logdir={root}/logs/20260101_000000/cpu/easybuild-logs/Foo-1.0-foss-2025a\n"
        f"[build] EASYBUILD_OUTPUT_STYLE=basic {keep_logs} failed '<exit-status>' Foo-1.0-foss-2025a {root}/logs/20260101_000000/cpu {root}/logs/20260101_000000/cpu/easybuild-logs/Foo-1.0-foss-2025a\n"
        f"[build] eb Bar-2.0-foss-2025a.eb --tmp-logdir={root}/logs/20260101_000000/cpu/easybuild-logs/Bar-2.0-foss-2025a\n"
        f"[build] EASYBUILD_OUTPUT_STYLE=basic {keep_logs} failed '<exit-status>' Bar-2.0-foss-2025a {root}/logs/20260101_000000/cpu {root}/logs/20260101_000000/cpu/easybuild-logs/Bar-2.0-foss-2025a\n"
        "# [checks] not configured\n"
        "# [caches] not configured\n"
        "# [logs] not configured\n"
    )


def _staged_or_plain(env: RunEnv, line: str) -> tuple[int, int]:
    out = env.go(line)
    assert out.code == 0, out.stderr
    return len(env.calls("staged.calls")), len(env.calls("eb.calls"))


def test_a_log_root_through_a_link_is_handed_on_by_its_physical_path(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    real = env.root / "real-logs"
    real.mkdir()
    os.symlink(real, env.root / "logs")
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    physical = real.resolve()
    assert out.result is not None
    log_dir = out.result["log_dir"]
    assert Path(log_dir).is_relative_to(physical), f"{log_dir} not under {physical}"
    assert "INFO [site] t: filesystems.log_root" in out.stderr


def test_a_fetch_downloads_only_the_modules_the_probe_finds_missing(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    out = env.go(
        "Foo-1.0-foss-2025a.eb --accept-eula-for=X\n",
        {"STUB_EB_MISSING": "Dep-3.0.eb"},
    )
    assert out.code == 0, out.stderr
    assert env.calls("eb.probes") == [
        "Foo-1.0-foss-2025a.eb --robot --accept-eula-for=X --missing-modules"
    ]
    fetches = [c for c in env.calls("eb.calls") if " --fetch" in c]
    assert fetches == ["Dep-3.0.eb --fetch --accept-eula-for=X"]


def test_a_wrapped_probe_fetches_every_missing_recipe_in_order(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    (tmp_path / "probe.txt").write_text(
        "== Running a parse hook\n\n3 out of 4 required modules missing:\n\n"
        "* Base/1.0 (Base-1.0.eb)\n"
        "* Render/2.0-accelerator-13.0\n(Render-2.0-accelerator-13.0.eb)\n"
        "* View/3.0 (View-3.0-\n  compiler-1.0.eb)\n\n== Temporary log file\n",
        encoding="utf-8",
    )
    out = env.go("View-3.0-compiler-1.0.eb\n", {"STUB_EB_DOWNLOAD": "1"})
    assert out.code == 0, out.stderr
    assert [c for c in env.calls("eb.calls") if " --fetch" in c] == [
        "Base-1.0.eb Render-2.0-accelerator-13.0.eb View-3.0-compiler-1.0.eb --fetch"
    ]
    assert ".eb-pipeline-staging/" in env.file_text("fetch.first.Base-1.0")
    assert env.staging_entries() == []


@pytest.mark.parametrize(
    "probe",
    [
        "",
        "2 out of 3 required modules missing:\n* Base/1.0 (Base-1.0.eb)\n",
        "1 out of 2 required modules missing:\n* Render/1.0\n== noisy log\n(Other.eb)\n",
        "1 out of 1 required modules missing:\n* Render/1.0 (truncated\n",
        "1 out of 1 required modules missing:\n* A/1 (A.eb)\n* B/1 (B.eb)\n",
        "2 out of 1 required modules missing:\n* A/1 (A.eb)\n* B/1 (B.eb)\n",
        "No missing modules!\n* A/1 (A.eb)\n",
    ],
)
def test_an_incomplete_probe_prevents_fetch_and_build(tmp_path: Path, probe: str) -> None:
    env = _setup_sources(tmp_path)
    (tmp_path / "probe.txt").write_text(probe, encoding="utf-8")
    out = env.go("Render-1.0.eb\n")
    assert out.code == 1, out.stderr
    assert "incomplete --missing-modules" in out.stderr
    assert "every module of its closure is installed" not in out.stderr
    assert env.calls("eb.calls") == []
    assert out.result is not None
    assert _phase_status(out.result, "sources") == "failed"
    assert out.result["lines"][0]["log"].endswith(".probe.log")
    assert env.staging_entries() == []


def test_an_explicit_no_missing_modules_report_skips_the_fetch(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    (tmp_path / "probe.txt").write_text("No missing modules!\n", encoding="utf-8")
    out = env.go("Render-1.0.eb\n")
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 1
    assert " --fetch" not in env.calls("eb.calls")[0]


def test_a_line_whose_closure_is_installed_fetches_nothing_unless_it_rebuilds(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    out = env.go(
        "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb --rebuild\n",
        {"STUB_EB_MISSING": "none"},
    )
    assert out.code == 0, out.stderr
    assert (
        "Foo-1.0-foss-2025a: every module of its closure is installed; nothing to fetch"
        in out.stderr
    )
    fetches = [c for c in env.calls("eb.calls") if " --fetch" in c]
    assert fetches == ["Bar-2.0-foss-2025a.eb --fetch"]


def test_a_fetch_downloads_into_staging_and_only_a_fetch_that_succeeds_moves_its_files(
    tmp_path: Path,
) -> None:
    env = _setup_sources(tmp_path)
    out = env.go(
        RUN_LIST,
        {"STUB_EB_DOWNLOAD": "1", "STUB_EB_FAIL": "Foo-1.0-foss-2025a"},
    )
    assert out.code == 1, out.stderr
    bar = env.root / "src" / "cpu" / "s" / "Bar-2.0-foss-2025a.tar.gz"
    assert bar.read_text(encoding="utf-8") == "downloaded\n", out.stderr
    assert not (env.root / "src" / "cpu" / "s" / "Foo-1.0-foss-2025a.tar.gz").exists()
    first = env.file_text("fetch.first.Bar-2.0-foss-2025a").strip()
    assert first.startswith(f"{env.root}/src/cpu/.eb-pipeline-staging/"), first
    env_file = env.file_text("env.fetch.Bar-2.0-foss-2025a")
    assert f":{env.root}/src/cpu:{env.root}/shared\n" in env_file, env_file
    assert env.staging_entries() == []


@pytest.mark.parametrize("contents", [b"downloaded\n", b"DOWNLOADED\n", b"part"])
def test_concurrent_prefetch_keeps_the_first_file_and_compares_bytes(
    tmp_path: Path, contents: bytes
) -> None:
    env = _setup_sources(tmp_path)
    dest = env.root / "src" / "cpu" / "s" / "Foo-1.0.tar.gz"
    dest.parent.mkdir(parents=True)
    dest.write_bytes(contents)
    inode = dest.stat().st_ino
    out = env.go("Foo-1.0.eb\n", {"STUB_EB_DOWNLOAD": "1"})
    assert dest.read_bytes() == contents
    assert dest.stat().st_ino == inode
    assert env.staging_entries() == []
    if contents == b"downloaded\n":
        assert out.code == 0, out.stderr
        assert len(env.calls("eb.calls")) == 2
    else:
        assert out.code == 1, out.stderr
        assert "different content" in out.stderr
        assert env.calls("eb.calls") == ["Foo-1.0.eb --fetch"]


def test_existing_symlink_is_never_a_source_match(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    dest = env.root / "src" / "cpu" / "s" / "Foo-1.0.tar.gz"
    dest.parent.mkdir(parents=True)
    other = tmp_path / "other"
    other.write_bytes(b"downloaded\n")
    dest.symlink_to(other)
    out = env.go("Foo-1.0.eb\n", {"STUB_EB_DOWNLOAD": "1"})
    assert out.code == 1, out.stderr
    assert dest.is_symlink() and other.read_bytes() == b"downloaded\n"
    assert env.calls("eb.calls") == ["Foo-1.0.eb --fetch"]
    assert env.staging_entries() == []


def test_a_run_removes_the_staging_directories_no_live_run_holds(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    staging = env.root / "src" / "cpu" / ".eb-pipeline-staging"
    for name in ("dead-1", "live-2"):
        (staging / name / "l" / "LibTIFF").mkdir(parents=True)
        (staging / name / "l" / "LibTIFF" / "tiff.tar.gz").write_text("", encoding="utf-8")
        (staging / f"{name}.lock").write_text("", encoding="utf-8")
    live = hold_lock(staging / "live-2.lock", posix=True)
    try:
        out = env.go(RUN_LIST)
        assert out.code == 0, out.stderr
        assert env.staging_entries() == ["live-2", "live-2.lock"]
        assert (
            "the staging directory of a run that ended without removing it"
            in out.stderr
        )
    finally:
        live.close()


def test_success_exits_zero_and_records_lines(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["exit_code"] == 0
    assert out.result["counts"]["success"] == 2
    assert len(out.result["lines"]) == 2
    assert "admission" in out.result["not_configured"]
    assert env.calls("keeplogs.calls") == []
    assert "INFO [build] cpu: Foo-1.0-foss-2025a: ok" in out.stderr


def test_successful_run_default_output_bytes_remain_unchanged(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(SINGLE_LIST)
    assert out.code == 0
    assert out.stdout == b""
    expected_stderr = (
        "INFO [licences] cpu: not configured\n"
        "INFO [shard] cpu: not configured\n"
        "INFO [sources] cpu: not configured\n"
        "INFO [admission] cpu: not configured\n"
        "INFO [checks] cpu: not configured\n"
        "INFO [caches] cpu: not configured\n"
        "INFO [logs] cpu: not configured\n"
        "INFO [build] cpu: Foo-1.0-foss-2025a: start\n"
        "INFO [build] cpu: Foo-1.0-foss-2025a: ok\n"
        f"INFO [summary] cpu: summary.json and summary.html written in {env.root}/logs/20260101_000000\n"
    )
    assert out.stderr == expected_stderr


def test_metrics_file_is_opt_in_and_atomically_replaced_after_a_run(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    metrics = env.root / "pipeline.prom"
    assert not metrics.exists()
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert not metrics.exists()

    metrics.write_text("stale\n", encoding="utf-8")
    os.chmod(metrics, 0o644)
    proc = env.driver(RUN_LIST, extra=["--metrics-file", str(metrics)], umask_octal="077")
    out = env.finish(proc)
    assert out.code == 0, out.stderr
    text = metrics.read_text(encoding="utf-8")
    assert "eb_pipeline_last_run_result{" in text, text
    assert "eb_pipeline_items_built{" in text, text
    assert "} 2\n" in text, text
    assert "stale" not in text, text
    assert (os.stat(metrics).st_mode & 0o777) == 0o644
    assert not any(p.name.endswith(".tmp") for p in env.root.iterdir())


def test_a_result_write_failure_does_not_leave_requested_metrics_stale(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    (env.root / "result.json").mkdir()
    metrics = env.root / "pipeline.prom"
    metrics.write_text("stale\n", encoding="utf-8")
    out = env.go(RUN_LIST, extra=["--metrics-file", str(metrics)])
    assert out.code == 1, out.stderr
    assert "cannot write" in out.stderr
    assert "result.json" in out.stderr
    text = metrics.read_text(encoding="utf-8")
    assert "eb_pipeline_last_run_result{" in text, text
    assert "stale" not in text, text


def test_failures_of_both_requested_outputs_are_reported_in_option_order(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    (env.root / "result.json").mkdir()
    metrics = env.root / "pipeline.prom"
    metrics.mkdir()
    out = env.go(RUN_LIST, extra=["--metrics-file", str(metrics)])
    assert out.code == 1, out.stderr
    result_at = out.stderr.find("result.json")
    metrics_at = out.stderr.find("cannot write metrics")
    assert result_at != -1 and metrics_at != -1 and result_at < metrics_at, out.stderr


def _assert_metrics_alias_refused(
    env: RunEnv, metrics: Path, resume: Path | None, json_option: str
) -> None:
    extra = ["--metrics-file", str(metrics)]
    if resume is not None:
        extra.extend(["--resume-result", str(resume)])
    proc = env.driver(RUN_LIST, extra=extra)
    out_b, err_b = proc.communicate(timeout=30.0)
    assert proc.returncode == 2, f"rc={proc.returncode} err={err_b!r}"
    stderr_s = err_b.decode("utf-8", errors="replace")
    assert f"{json_option} and --metrics-file must name different files" in stderr_s, stderr_s
    assert env.calls("eb.calls") == []
    assert out_b == b""


def test_metrics_cannot_alias_result_lexically_canonically_or_by_hard_link(tmp_path: Path) -> None:
    for kind in ("lexical", "canonical", "hard-link"):
        env = RunEnv.create(tmp_path / kind)
        result = env.root / "result.json"
        result.write_text("keep result\n", encoding="utf-8")
        metrics = _output_alias(result, kind)
        _assert_metrics_alias_refused(env, metrics, None, "--result")
        assert result.read_text(encoding="utf-8") == "keep result\n", kind


def test_metrics_cannot_alias_resume_result_lexically_canonically_or_by_hard_link(
    tmp_path: Path,
) -> None:
    for kind in ("lexical", "canonical", "hard-link"):
        env = RunEnv.create(tmp_path / kind)
        resume = env.root / "prior.json"
        resume.write_text("keep prior\n", encoding="utf-8")
        metrics = _output_alias(resume, kind)
        _assert_metrics_alias_refused(env, metrics, resume, "--resume-result")
        assert resume.read_text(encoding="utf-8") == "keep prior\n", kind
        assert not (env.root / "result.json").exists(), kind


def test_metrics_cannot_share_one_file_with_both_json_roles(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    shared = env.root / "result.json"
    shared.write_text("keep shared\n", encoding="utf-8")
    _assert_metrics_alias_refused(env, shared, shared, "--result")
    assert shared.read_text(encoding="utf-8") == "keep shared\n"


def test_plan_out_cannot_alias_the_result_lexically_canonically_or_by_hard_link(
    tmp_path: Path,
) -> None:
    for kind in ("lexical", "canonical", "hard-link"):
        env = RunEnv.create(tmp_path / kind)
        result = env.root / "result.json"
        result.write_text("keep result\n", encoding="utf-8")
        plan = _output_alias(result, kind)
        proc = env.driver(RUN_LIST, extra=["--plan-out", str(plan)])
        _, err_b = proc.communicate(timeout=30.0)
        assert proc.returncode == 2, kind
        stderr_s = err_b.decode("utf-8", errors="replace")
        assert "--result and --plan-out must name different files" in stderr_s, stderr_s
        assert result.read_text(encoding="utf-8") == "keep result\n", kind
        assert env.calls("eb.calls") == []


def test_result_phases_follow_the_pipeline_order(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    names = [p["name"] for p in out.result["phases"]]
    in_order = [n for n in PHASES if n in names]
    assert names == in_order
    assert names[0] == "preflight"
    assert len(out.result["not_configured"]) > 0


def test_the_result_records_how_long_each_line_phase_and_run_took(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    build = float(_result_phase(out.result, "build")["duration_seconds"])
    assert math.isfinite(build), out.result
    for line in out.result["lines"]:
        took = float(line["duration_seconds"])
        assert math.isfinite(took) and took <= build, line
    assert "duration_seconds" not in _result_phase(out.result, "preflight")
    run_dur = float(out.result["duration_seconds"])
    assert math.isfinite(run_dur) and build <= run_dur, out.result


def test_a_leading_dash_easystack_entry_uses_its_robot_path(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[sources]\n")
    robot = env.root / "robot"
    robot.mkdir()
    (robot / "-Robot-1.0.eb").write_text("# robot-only easyconfig\n", encoding="utf-8")
    write_exec(
        env.stubs / "eb",
        r"""#!/bin/sh
D="${STUB_DIR:?}"
operand=
robot=
separator=
for arg
do
  if [ -n "$separator" ]; then
    [ -z "$operand" ] || exit 91
    operand=$arg
  else
    case "$arg" in
      --) separator=1;;
      --robot=*) robot=${arg#--robot=};;
      --robot-paths=*) robot=${arg#--robot-paths=}; robot=${robot%%:*};;
    esac
  fi
done
[ "$operand" = "-Robot-1.0.eb" ] || exit 92
[ -n "$robot" ] && [ -f "$robot/$operand" ] || exit 93
[ ! -e "$operand" ] || exit 94
printf '%s\n' "$*" >> "$D/eb.calls"
case " $* " in *" --missing-modules "*) echo " * Robot/1.0 ($operand)";; esac
""",
    )
    easystack = (
        f"easyconfigs:\n  - '-Robot-1.0.eb':\n      options:\n        robot: '{robot}'\n"
    )
    plan_path = env.root / "plan.json"
    out = env.finish(
        env.driver_named("edge.yml", easystack, extra=["--plan-out", str(plan_path)])
    )
    assert out.code == 0, out.stderr
    called = env.calls("eb.calls")
    assert len(called) == 3, called
    assert called[0] == f"--robot --robot={robot} --missing-modules -- -Robot-1.0.eb"
    assert called[1] == f"--fetch --robot-paths={robot}: -- -Robot-1.0.eb"
    assert called[2].startswith(f"--robot={robot} --tmp-logdir="), called
    assert called[2].endswith(" -- -Robot-1.0.eb"), called
    assert out.result is not None
    assert out.result["lines"][0]["easyconfig"] == "-Robot-1.0.eb"
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    build_phase = _named(plan, "phases", "name", "build")
    assert build_phase["commands"][0]["argv"][-1] == "-Robot-1.0.eb"


def test_easystack_special_names_stay_single_plan_arguments(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    lam = "\u03bb"
    plan_path = env.root / f"plan with {lam}.json"
    out = env.finish(
        env.driver_named(
            f"stack with {lam}.yml",
            f"easyconfigs:\n  - space name.eb\n  - {lam}-name.eb\n",
            extra=["--dry-run", "--plan-out", str(plan_path)],
        )
    )
    assert out.code == 0, out.stderr
    assert out.stderr == "INFO [run] cpu: dry run: nothing executed\n"
    raw_bytes = plan_path.read_bytes()
    assert lam.encode("utf-8") in raw_bytes
    plan = json.loads(raw_bytes.decode("utf-8"))
    assert plan["list"] == str(env.root / f"stack with {lam}.yml")
    build_phase = _named(plan, "phases", "name", "build")
    operands = [
        c["argv"][1]
        for c in build_phase["commands"]
        if str(c.get("name", "")).startswith("build:")
    ]
    assert operands == ["space name.eb", f"{lam}-name.eb"]
    assert b"eb 'space name.eb'" in out.stdout
    assert f"eb '{lam}-name.eb'".encode("utf-8") in out.stdout
    assert env.calls("eb.calls") == []


def test_one_failed_line_exits_one_never_a_sum(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(
        "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\nBaz-3.0-foss-2025a.eb\n",
        {"STUB_EB_FAIL": "Foo-1.0-foss-2025a,Baz-3.0-foss-2025a"},
    )
    assert out.code == 1, out.stderr
    assert out.result is not None
    assert out.result["counts"]["failed"] == 2
    assert out.result["counts"]["success"] == 1
    k = env.calls("keeplogs.calls")
    assert len(k) == 2
    assert k[0].startswith("failed 1 Foo-1.0-foss-2025a "), k


def test_the_module_wrapper_purges_then_loads_each_init_module_in_order(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.with_modules("", ["EESSI/2026.06", "EESSI-extend/2026.06-easybuild"])
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 2
    assert env.calls("module.calls")[:3] == [
        "purge",
        "load EESSI/2026.06",
        "load EESSI-extend/2026.06-easybuild",
    ]


def test_eessi_commands_do_not_inherit_another_install_mode_or_cpu_override(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "\n[modules.eessi]\nsite_install = true\n")
    init = (
        '[ -z "${EESSI_CVMFS_INSTALL+x}" ] || exit 17\n'
        '[ -z "${EESSI_SOFTWARE_SUBDIR_OVERRIDE+x}" ] || exit 18\n'
        '[ "${EESSI_SITE_INSTALL:-}" = 1 ] || exit 19\n'
    )
    env.with_modules(init, ["EESSI/2026.06", "EESSI-extend/2026.06-easybuild"])
    out = env.go(
        SINGLE_LIST,
        {
            "EESSI_CVMFS_INSTALL": "1",
            "EESSI_SOFTWARE_SUBDIR_OVERRIDE": "x86_64/amd/zen4",
        },
    )
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 1


def test_eessi_commands_do_not_inherit_default_or_custom_target_overrides(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path,
        '\n[modules.eessi]\nsite_install = true\n'
        'cpu_override_var = "SITE_CPU_OVERRIDE"\n'
        'accel_override_var = "SITE_ACCEL_OVERRIDE"\n',
    )
    init = (
        '[ -z "${EESSI_SOFTWARE_SUBDIR_OVERRIDE+x}" ] || exit 17\n'
        '[ -z "${EESSI_ACCELERATOR_TARGET_OVERRIDE+x}" ] || exit 18\n'
        '[ -z "${SITE_CPU_OVERRIDE+x}" ] || exit 19\n'
        '[ -z "${SITE_ACCEL_OVERRIDE+x}" ] || exit 20\n'
    )
    env.with_modules(init, ["EESSI/2026.06"])
    out = env.go(
        SINGLE_LIST,
        {
            "EESSI_SOFTWARE_SUBDIR_OVERRIDE": "x86_64/amd/zen4",
            "EESSI_ACCELERATOR_TARGET_OVERRIDE": "accel/nvidia/cc90",
            "SITE_CPU_OVERRIDE": "x86_64/amd/zen4",
            "SITE_ACCEL_OVERRIDE": "accel/nvidia/cc90",
        },
    )
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 1


def test_the_module_wrapper_uses_the_bootstrap_modulepath_before_the_init_modules(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path,
        '\n[modules.eessi]\nbootstrap_modulepath = "/sw/noarch/modulefiles/all"\n',
    )
    env.with_modules("", ["EESSI/2026.06", "EasyBuild/5.4.2"])
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("module.calls")[:4] == [
        "purge",
        "use /sw/noarch/modulefiles/all",
        "load EESSI/2026.06",
        "load EasyBuild/5.4.2",
    ]


def test_a_module_that_does_not_load_fails_the_line(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.with_modules("", ["Missing/1.0"])
    out = env.go(SINGLE_LIST)
    assert out.code == 1, out.stderr
    assert env.calls("eb.calls") == []
    assert out.result is not None
    assert out.result["counts"]["failed"] == 1
    assert env.calls("module.calls") == [
        "purge",
        "load Missing/1.0",
        "purge",
        "load Missing/1.0",
    ]


def test_admission_refused_after_n_attempts_exits_78(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_OK_AT": "0"})
    assert out.code == 78, out.stderr
    assert "admission refused after 3 attempts" in out.stderr
    assert '{"admitted":false,"attempt":3}' in out.stderr
    assert env.calls("eb.calls") == []
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 3
    assert out.result["admission"][0]["outcome"] == "refused"
    assert out.result["counts"]["skipped"] == 2


def test_admission_retries_keep_the_last_valid_json_report(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(
        RUN_LIST,
        {"STUB_ADMIT_OK_AT": "0", "STUB_ADMIT_TRAILER": "{not json}"},
    )
    assert out.code == 78, out.stderr
    assert out.result is not None
    admission = out.result["admission"][0]
    assert admission["attempts"] == 3
    assert admission["last_json"] == '{"admitted":false,"attempt":3}'


def test_admission_admitted_on_second_attempt(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_OK_AT": "2"})
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 2
    assert out.result["admission"][0]["outcome"] == "admitted"
    assert len(env.calls("eb.calls")) == 2


def test_an_admission_step_that_never_started_is_retried(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_FAIL_EXIT": "1", "STUB_ADMIT_FAIL_UNTIL": "1"})
    assert out.code == 0, out.stderr
    assert "the admission step did not start (exit 1) on attempt 1 of 3" in out.stderr
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 2
    assert out.result["admission"][0]["outcome"] == "admitted"
    assert len(env.calls("eb.calls")) == 2


def test_an_admission_step_that_never_starts_fails_after_the_last_attempt(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_FAIL_EXIT": "1"})
    assert out.code == 1, out.stderr
    assert (
        "admission failed: the admission step never started (exit 1) in 3 attempts"
        in out.stderr
    )
    assert env.calls("admit.count") == ["3"]
    assert env.calls("eb.calls") == []
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 3
    assert out.result["admission"][0]["outcome"] == "failed"
    assert "last_json" not in out.result["admission"][0]
    admission = next(item for item in out.result["phases"] if item["name"] == "admission")
    assert admission["status"] == "failed"


def test_a_failed_stack_admit_that_reported_json_ends_the_run_at_once(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(
        RUN_LIST,
        {
            "STUB_ADMIT_FAIL_EXIT": "1",
            "STUB_ADMIT_FAIL_JSON": '{"error":"quota source unreadable"}',
        },
    )
    assert out.code == 1, out.stderr
    assert "admission failed: stack admit exited 1" in out.stderr
    assert env.calls("admit.count") == ["1"]
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 1
    assert out.result["admission"][0]["outcome"] == "failed"
    assert out.result["admission"][0]["last_json"] == '{"error":"quota source unreadable"}'


def test_a_stack_admit_usage_error_ends_the_run_with_usage(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_FAIL_EXIT": "2"})
    assert out.code == 2, out.stderr
    assert "admission failed: stack admit exited 2" in out.stderr
    assert env.calls("admit.count") == ["1"]
    assert out.result is not None
    assert out.result["admission"][0]["attempts"] == 1
    assert out.result["admission"][0]["outcome"] == "failed"


def test_each_unit_releases_its_reservation_when_it_ends(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    held = env.reservations_here("flock")
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("admit.saw") == ["free", "free"]
    assert not held.exists(), out.stderr
    assert "INFO [admission] cpu: released" in out.stderr


def test_a_reservation_another_writer_rewrote_is_kept(tmp_path: Path) -> None:
    for phase, kept in (("forecast", True), ("waiting", True), ("admitted", False)):
        env = RunEnv.create(tmp_path / phase, RUN_ADMISSION)
        held = env.reservations_here("flock")
        out = env.go(RUN_LIST, {"STUB_ADMIT_PHASE": phase})
        assert out.code == 0, f"{phase}: {out.stderr}"
        assert held.exists() == kept, f"{phase}: {out.stderr}"
        assert ("no longer this job's admitted reservation" in out.stderr) == kept, (
            f"{phase}: {out.stderr}"
        )


def test_the_release_waits_for_the_admission_lock(tmp_path: Path) -> None:
    for kind in ("flock", "posix"):
        env = RunEnv.create(tmp_path / kind, RUN_ADMISSION)
        held = env.reservations_here(kind)
        lock = hold_lock(env.root / "admission.lock", posix=(kind == "posix"))
        ready = ReadyFifo(env.root / f"admit-{kind}.fifo")
        proc = env.driver(RUN_LIST, {"STUB_READY_FIFO": str(ready.path)})
        try:
            ready.wait()
            assert proc.poll() is None, f"{kind}: the run ended while the lock was held"
            assert held.exists(), kind
            lock.close()
            out = env.finish(proc)
            assert out.code == 0, f"{kind}: {out.stderr}"
            assert not held.exists(), f"{kind}: {out.stderr}"
        finally:
            lock.close()
            ready.close()
            _kill_and_reap(proc)


def test_build_phase_is_skipped_when_admission_refuses_before_any_line(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION)
    out = env.go(RUN_LIST, {"STUB_ADMIT_OK_AT": "0"})
    assert out.code == 78, out.stderr
    assert out.result is not None
    assert _result_phase(out.result, "admission")["status"] == "refused"
    b = _result_phase(out.result, "build")
    assert b["status"] == "skipped", b
    assert "admission refused" in b["note"], b


def test_build_phase_is_refused_when_every_line_that_ran_was_refused(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", {"STUB_STAGED_CODE": "2"})
    assert out.code == 78, out.stderr
    assert out.result is not None
    assert _result_phase(out.result, "build")["status"] == "refused"


def test_admission_required_without_config_refuses(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, "[admission]\nrequired = true\ndefault_footprint = 500\n"
    )
    out = env.go(RUN_LIST)
    assert out.code == 78, out.stderr
    assert env.calls("eb.calls") == []


def test_staged_rebuild_refusal_is_translated(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", {"STUB_STAGED_CODE": "2"})
    assert out.code == 78, out.stderr
    assert out.result is not None
    line = out.result["lines"][0]
    assert line["status"] == "refused"
    assert line["translated_from"] == 2
    assert "refusal" in line["note"]
    assert len(env.calls("staged.calls")) == 1
    assert env.calls("eb.calls") == []


def test_a_held_state_root_lock_refuses_the_line_when_lock_timeout_runs_out(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\nlock_timeout = 1\n")
    r = str(env.root)
    text = env.site.read_text(encoding="utf-8").replace(
        "staged = true", f'staged = true\nstate_root = "{r}/state"'
    )
    env.site.write_text(text, encoding="utf-8")
    env.install_module("Foo/1.0-foss-2025a.lua")
    (env.root / "state").mkdir()
    held = hold_lock(env.root / "state" / ".lock", posix=False)
    try:
        out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", {"STUB_STAGED_LOCKS": "1"})
    finally:
        held.close()
    assert out.code == 78, out.stderr
    c = env.calls("staged.calls")
    assert f" --state-root {r}/state --lock-timeout 1 " in c[0], c
    why = (
        f"another eb-staged-rebuild holds the lock at {r}/state/.lock, "
        "and rebuild.lock_timeout (1 s) ran out"
    )
    assert out.result is not None
    line = out.result["lines"][0]
    assert line["status"] == "refused"
    assert line["exit_code"] == 78
    assert line["translated_from"] == 2
    assert line["note"] == f"eb-staged-rebuild exit 2: {why}; translated to refused (78)"
    assert f"cpu: Foo-1.0-foss-2025a: refused (exit 2): {why}\n" in out.stderr


def test_lock_timeout_zero_refuses_at_once_at_the_tool_default_state_root(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\nlock_timeout = 0\n")
    r = str(env.root)
    env.install_module("Foo/1.0-foss-2025a.lua")
    from_env = f"{r}/env-state"
    cases: list[tuple[str, dict[str, str | None]]] = [
        (f"{r}/install/.eb-staged-rebuild", {}),
        (from_env, {"EB_STAGED_REBUILD_STATE_ROOT": from_env}),
    ]
    for state_root, extra_vars in cases:
        Path(state_root).mkdir(parents=True, exist_ok=True)
        held = hold_lock(Path(state_root) / ".lock", posix=False)
        try:
            (env.root / "staged.calls").unlink(missing_ok=True)
            vars_map = dict(extra_vars)
            vars_map["STUB_STAGED_LOCKS"] = "1"
            out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", vars_map)
        finally:
            held.close()
        assert out.code == 78, f"{state_root}: {out.stderr}"
        assert " --lock-timeout 0 " in env.calls("staged.calls")[0]
        assert out.result is not None
        assert out.result["lines"][0]["note"] == (
            f"eb-staged-rebuild exit 2: another eb-staged-rebuild holds the lock at "
            f"{state_root}/.lock, and rebuild.lock_timeout (0 s) ran out; "
            "translated to refused (78)"
        )


def test_a_held_lock_other_than_the_state_roots_is_named_alone(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    r = str(env.root)
    text = env.site.read_text(encoding="utf-8").replace(
        "staged = true", f'staged = true\nstate_root = "{r}/state"'
    )
    env.site.write_text(text, encoding="utf-8")
    env.install_module("Foo/1.0-foss-2025a.lua")
    (env.root / "ledger").mkdir()
    ledger = f"{r}/ledger/.lock"
    held = hold_lock(Path(ledger), posix=False)
    try:
        out = env.go(
            "Foo-1.0-foss-2025a.eb --rebuild\n",
            {"STUB_STAGED_LOCKS": "1", "STUB_STAGED_LOCK": ledger},
        )
    finally:
        held.close()
    assert out.code == 78, out.stderr
    assert f" --state-root {r}/state --lock-timeout 600 " in env.calls("staged.calls")[0]
    assert out.result is not None
    assert out.result["lines"][0]["note"] == (
        f"eb-staged-rebuild exit 2: another eb-staged-rebuild holds the lock at "
        f"{ledger}; translated to refused (78)"
    )


def test_a_held_lock_at_a_state_root_a_module_sets_names_lock_timeout(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\nlock_timeout = 0\n")
    r = str(env.root)
    env.install_module("Foo/1.0-foss-2025a.lua")
    mod_root = f"{r}/module-state"
    init = (
        'if [ "$2 $3" = "load StateRoot/1.0" ]; then\n'
        '    echo "load StateRoot/1.0" >> "$STUB_DIR/module.calls"\n'
        '    echo \'{"env":{"EB_STAGED_REBUILD_STATE_ROOT":"'
        f'{mod_root}'
        '"},"unset":{},"_mlstatus":true}\'\n'
        "    exit 0\n"
        "fi\n"
    )
    env.with_modules(init, ["StateRoot/1.0"])
    Path(mod_root).mkdir()
    lock = f"{mod_root}/.lock"
    held = hold_lock(Path(lock), posix=False)
    try:
        out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", {"STUB_STAGED_LOCKS": "1"})
    finally:
        held.close()
    assert out.code == 78, out.stderr
    assert "load StateRoot/1.0" in env.calls("module.calls")
    c = env.calls("staged.calls")
    assert "--state-root" not in c[0] and " --lock-timeout 0 " in c[0], c
    why = (
        f"another eb-staged-rebuild holds the lock at {lock}, and "
        "rebuild.lock_timeout (0 s) ran out if that is the state root's lock: "
        "rebuild.state_root is unset, and eb-pipeline cannot see a state root "
        "that a module sets in EB_STAGED_REBUILD_STATE_ROOT"
    )
    assert out.result is not None
    line = out.result["lines"][0]
    assert line["status"] == "refused"
    assert line["note"] == f"eb-staged-rebuild exit 2: {why}; translated to refused (78)"
    assert f"cpu: Foo-1.0-foss-2025a: refused (exit 2): {why}\n" in out.stderr


def test_each_staged_line_passes_its_own_run_id(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    env.install_module("Bar/2.0-foss-2025a.lua")
    list_text = (
        "Foo-1.0-foss-2025a.eb --rebuild\n"
        "Bar-2.0-foss-2025a.eb -f\n"
        "Foo-1.0-foss-2025a.eb --force\n"
    )
    out = env.go(list_text)
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["counts"]["success"] == 3
    def ebp(label: str) -> str:
        return "ebp-" + hashlib.sha256(f"r1-{label}".encode()).hexdigest()[:16]

    assert env.calls("staged.runs") == [
        ebp("Foo-1.0-foss-2025a"),
        ebp("Bar-2.0-foss-2025a"),
        ebp("Foo-1.0-foss-2025a.2"),
    ]
    assert env.calls("eb.calls") == []

    again = env.go(list_text)
    assert again.code == 78, again.stderr
    assert again.result is not None
    assert again.result["counts"]["refused"] == 3
    assert again.result["lines"][0]["translated_from"] == 2


def test_rebuild_line_without_installed_module_warns_and_runs_plain_eb(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    warn = (
        f"WARN [build] cpu: Foo-1.0-foss-2025a: no module file "
        f"{env.root}/install/modules/all/Foo/1.0-foss-2025a[.lua] "
        "on the node that built it; the rebuild ran as plain eb"
    )
    assert warn in out.stderr, out.stderr
    assert len(env.calls("eb.calls")) == 1
    assert env.calls("staged.calls") == []

    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert "no module file" not in out.stderr
    assert len(env.calls("staged.calls")) == 1


def test_staged_rebuild_failure_is_a_failure(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n", {"STUB_STAGED_CODE": "1"})
    assert out.code == 1, out.stderr


def test_unsharded_plan_builds_the_list_and_exits_zero(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    out = env.go(RUN_LIST, {"STUB_SHARD": "unsharded"})
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["sharded"] is False
    assert _result_phase(out.result, "shard")["status"] == "unsharded"
    assert len(env.calls("eb.calls")) == 2


def test_unsharded_note_names_the_configured_planner_code(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path,
        '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\nplanner_exit_unsharded = 5\n',
    )
    out = env.go(RUN_LIST, {"STUB_SHARD_EXIT": "5"})
    assert out.code == 0, out.stderr
    assert out.result is not None
    shard = _result_phase(out.result, "shard")
    assert shard["status"] == "unsharded"
    assert shard["exit_code"] == 5
    note = shard["note"]
    assert "exit 5" in note and "exit 3" not in note, note
    assert len(env.calls("eb.calls")) == 2


def test_sharded_plan_admits_each_unit_with_its_footprint(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["sharded"] is True
    assert out.result["lines"][0]["unit"] == "shard-01"
    admits = [l for l in env.calls("eb-stack.calls") if l.startswith("admit")]
    assert len(admits) == 2
    assert "--footprint 111" in admits[0]
    assert "--footprint 222" in admits[1]


def test_shard_planner_runs_inside_the_module_wrapper(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    lmod = env.root / "lmod"
    write_exec(lmod, RUN_MODULE_INIT)
    text = env.site.read_text(encoding="utf-8").replace(
        "init = []",
        f'init = ["EESSI/2026.06", "EESSI-extend"]\nlmod_cmd = "{lmod}"',
    )
    env.site.write_text(text, encoding="utf-8")
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert env.file_text("shard.filterdeps").strip() == "M4,Bison"
    assert env.calls("module.loads")[:2] == ["EESSI/2026.06", "EESSI-extend"]


def test_shard_failure_exits_one(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    out = env.go(RUN_LIST, {"STUB_SHARD": "fail"})
    assert out.code == 1, out.stderr
    assert env.calls("eb.calls") == []


def test_shard_phase_leaves_out_installed_modules_dirs_not_created_yet(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path,
        '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n'
        'installed_modules_dirs = ["@ROOT@/eessi/modules/all", "@ROOT@/site/modules/all"]\n'
        'installed_modules_dirs_from_env = ["STUB_MODS"]\n',
    )
    r = env.rooted()
    (env.root / "eessi" / "modules" / "all").mkdir(parents=True)
    user = f"{r}/user/modules/all"
    out = env.go(RUN_LIST, {"STUB_MODS": user})
    assert out.code == 0, out.stderr
    c = env.calls("eb-stack.calls")
    dirs = [part.split(" ", 1)[0] for part in c[0].split(" --installed-modules-dir ")[1:]]
    assert dirs == [f"{r}/eessi/modules/all"], c
    for d in ("site", "user"):
        assert (
            f"WARN [shard] cpu: {r}/{d}/modules/all does not exist; no module counts as installed there"
            in out.stderr
        ), out.stderr
    assert len(env.calls("eb.calls")) == 2


def test_tool_below_min_version_exits_two_before_any_work(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    text = env.site.read_text(encoding="utf-8").replace(
        'min_version = "0.2"', 'min_version = "9.0"'
    )
    env.site.write_text(text, encoding="utf-8")
    out = env.go(RUN_LIST)
    assert out.code == 2, out.stderr
    assert "below min_version" in out.stderr
    assert env.calls("eb.calls") == []


def test_keep_failed_runs_with_the_basic_output_style(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    write_exec(
        env.stubs / "eb-keep-logs",
        '#!/bin/sh\n'
        'case "$1" in --version) echo "eb-keep-logs 0.2.0"; exit 0;; esac\n'
        'echo "$1 ${EASYBUILD_OUTPUT_STYLE:-unset}" >> "$STUB_DIR/keeplogs.style"\n',
    )
    out = env.go(
        SINGLE_LIST,
        {"STUB_EB_FAIL": "Foo-1.0-foss-2025a", "EASYBUILD_OUTPUT_STYLE": "rich"},
    )
    assert out.code == 1, out.stderr
    assert env.calls("keeplogs.style") == ["failed basic"]
    assert "EASYBUILD_OUTPUT_STYLE=rich" in env.file_text("env.build.Foo-1.0-foss-2025a")


def test_sigterm_is_forwarded_and_exit_is_143(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    ready = ReadyFifo(env.root / "ready.fifo")
    proc = env.driver(RUN_LIST, {"STUB_EB_SLEEP": "1", "STUB_READY_FIFO": str(ready.path)})
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        ready.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert (env.root / "termed").exists(), "child saw SIGTERM"
    assert len(env.calls("eb.calls")) == 1, "no further line started"
    assert out.result is not None
    assert out.result["exit_code"] == 143
    assert out.result["interrupted_by"] == "SIGTERM"
    lines = out.result["lines"]
    assert len(lines) == 2, lines
    assert lines[0]["easyconfig"] == "Foo-1.0-foss-2025a.eb"
    assert lines[1]["status"] == "skipped"
    assert lines[1]["easyconfig"] == "Bar-2.0-foss-2025a.eb"


def test_a_result_that_cannot_be_written_does_not_replace_the_signal_exit(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    (env.root / "result.json").mkdir()
    ready = ReadyFifo(env.root / "ready.fifo")
    proc = env.driver(RUN_LIST, {"STUB_EB_SLEEP": "1", "STUB_READY_FIFO": str(ready.path)})
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        ready.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert "result.json" in out.stderr


def test_a_result_that_cannot_be_written_fails_a_run_that_no_signal_ended(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    (env.root / "result.json").mkdir()
    out = env.go(RUN_LIST)
    assert out.code == 1, out.stderr
    assert "result.json" in out.stderr


def test_sigterm_during_source_prefetch_records_every_line(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[sources]\n")
    ready = ReadyFifo(env.root / "ready.fifo")
    proc = env.driver(RUN_LIST, {"STUB_EB_SLEEP": "1", "STUB_READY_FIFO": str(ready.path)})
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        ready.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert out.result is not None
    lines = out.result["lines"]
    assert len(lines) == 2, lines
    assert lines[0]["easyconfig"] == "Foo-1.0-foss-2025a.eb"
    assert lines[0]["phase"] == "sources"
    assert lines[0]["status"] == "failed"
    assert lines[0]["exit_code"] == 143
    assert lines[1]["easyconfig"] == "Bar-2.0-foss-2025a.eb"
    assert lines[1]["status"] == "skipped"


def test_sigterm_reaches_descendants_of_the_running_command(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    write_exec(
        env.root / "descendant",
        '#!/bin/sh\n'
        'trap \'echo term > "$STUB_DIR/descendant.termed"; printf x > "$STUB_TERM_FIFO"; exit 0\' TERM\n'
        'printf x > "$STUB_READY_FIFO"\n'
        'while [ -d "$STUB_DIR" ]; do\n'
        '  sleep 3600 &\n'
        '  pid=$!\n'
        '  wait $pid\n'
        'done\n',
    )
    ready = ReadyFifo(env.root / "descendant.ready.fifo")
    term = ReadyFifo(env.root / "descendant.term.fifo")
    proc = env.driver(
        RUN_LIST,
        {
            "STUB_EB_DESCENDANT": "1",
            "STUB_READY_FIFO": str(ready.path),
            "STUB_TERM_FIFO": str(term.path),
        },
    )
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        term.wait()
        out = env.finish(proc)
    finally:
        ready.close()
        term.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert (env.root / "descendant.termed").is_file()


def test_dry_run_default_output_remains_byte_for_byte_unchanged(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST, extra=["--dry-run"])
    assert out.code == 0
    assert out.stdout == _historical_dry_run(env).encode("utf-8")
    assert out.stderr == "INFO [run] cpu: dry run: nothing executed\n"
    assert env.calls("eb.calls") == []


def test_dry_run_succeeds_when_its_output_consumer_closes(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    proc = env.driver(RUN_LIST, extra=["--dry-run"], closed_stdout=True)
    out = env.finish(proc)
    assert out.code == 0, out.stderr
    assert out.stderr == "INFO [run] cpu: dry run: nothing executed\n"


def test_plan_out_records_the_run_plan_without_changing_dry_run_output(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    plan = env.root / "run-plan.json"
    plan.write_bytes(b"complete old plan\n")
    old_inode = os.stat(plan).st_ino
    out = env.go(RUN_LIST, extra=["--dry-run", "--plan-out", str(plan)])
    assert out.code == 0
    assert out.stdout == _historical_dry_run(env).encode("utf-8")
    assert out.stderr == "INFO [run] cpu: dry run: nothing executed\n"
    assert env.calls("eb.calls") == []
    assert os.stat(plan).st_ino != old_inode
    raw = plan.read_bytes()
    assert raw.endswith(b"\n")
    val = json.loads(raw.decode("utf-8"))
    assert val["kind"] == "plan"
    assert val["target"] == "cpu"
    assert val["run_id"] == "r1"
    assert val["lines"] == 2
    assert val["log_dir"] == str(env.root / "logs" / STAMP / "cpu")


def test_plan_out_failure_starts_no_phase_command(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    plan = env.root / "absent" / "run-plan.json"
    out = env.go(RUN_LIST, extra=["--plan-out", str(plan)])
    assert out.code == 1, out.stderr
    assert "cannot write plan" in out.stderr
    assert env.calls("eb.calls") == []


def test_a_real_run_writes_its_plan(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    plan = env.root / "run-plan.json"
    out = env.go(RUN_LIST, extra=["--plan-out", str(plan)])
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 2
    val = json.loads(plan.read_text(encoding="utf-8"))
    assert val["kind"] == "plan"
    assert val["target"] == "cpu"
    assert val["run_id"] == "r1"


def test_oom_preflight_skips_every_build_when_eb_stack_reports_a_risk(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    env.use_eb_stack_from_path()
    out = env.go(
        RUN_LIST,
        {"STUB_OOM_COUNT": "2"},
        extra=["--oom-preflight", "--node", "16:32768:x86_64/amd/zen4"],
    )
    assert out.code == 78, out.stderr
    assert env.calls("eb.calls") == []
    assert env.file_text("oom.node").strip() == "16:32768:x86_64/amd/zen4"
    plan_yml = env.file_text("oom-plan.yml")
    assert "Foo-1.0-foss-2025a.eb" in plan_yml
    assert "Bar-2.0-foss-2025a.eb" in plan_yml
    assert out.result is not None
    assert out.result["counts"]["skipped"] == 2
    assert _result_phase(out.result, "preflight")["status"] == "refused"
    assert _result_phase(out.result, "build")["status"] == "skipped"
    assert (
        "OOM preflight found 2 risk(s) for node 16:32768:x86_64/amd/zen4; build skipped"
        in out.stderr
    )


def test_oom_preflight_continues_only_from_eb_stacks_zero_count(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.use_eb_stack_from_path()
    out = env.go(RUN_LIST, extra=["--oom-preflight", "--node", "8:65536"])
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 2
    expected_call = (
        f"oom --easystack {env.root}/logs/{STAMP}/cpu/oom-preflight.yml --node 8:65536"
    )
    assert env.calls("eb-stack.calls")[0] == expected_call


def test_malformed_oom_output_fails_closed_before_a_build(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.use_eb_stack_from_path()
    out = env.go(
        RUN_LIST,
        {"STUB_OOM_OUTPUT": "fits=2 builds=2 nodes=1"},
        extra=["--oom-preflight", "--node", "8:65536"],
    )
    assert out.code == 1, out.stderr
    assert env.calls("eb.calls") == []
    assert "printed no `oom=N` line" in out.stderr


def test_dry_runs_and_input_errors_leave_the_result_file_alone(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    old = {"kind": "an earlier run"}
    (env.root / "result.json").write_text(json.dumps(old), encoding="utf-8")
    out = env.go(RUN_LIST, extra=["--dry-run"])
    assert out.code == 0, out.stderr
    assert out.result == old
    out = env.go("\n")
    assert out.code == 2, out.stderr
    assert out.result == old
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None and out.result["kind"] == "result"


def test_staged_rebuild_needs_all_three_conditions(tmp_path: Path) -> None:
    for idx, opt in enumerate(("--rebuild", "-f", "--force")):
        env = RunEnv.create(tmp_path / f"opt_{idx}", "[rebuild]\nstaged = true\n")
        env.install_module("Foo/1.0-foss-2025a.lua")
        assert _staged_or_plain(env, f"Foo-1.0-foss-2025a.eb {opt}\n") == (1, 0), opt

    env = RunEnv.create(tmp_path / "no_ext", "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (1, 0)

    env = RunEnv.create(tmp_path / "not_installed", "[rebuild]\nstaged = true\n")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (0, 1)

    env = RunEnv.create(tmp_path / "no_opt", "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --robot\n") == (0, 1)

    env = RunEnv.create(tmp_path / "staged_false", "[rebuild]\nstaged = false\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (0, 1)

    env = RunEnv.create(tmp_path / "no_section")
    env.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (0, 1)


def test_lookalike_options_do_not_trigger_staged_rebuild(tmp_path: Path) -> None:
    for idx, opt in enumerate(
        ("--force-download", "--rebuild-from-scratch", "--forcefoo", "-fx")
    ):
        env = RunEnv.create(tmp_path / f"la_{idx}", "[rebuild]\nstaged = true\n")
        env.install_module("Foo/1.0-foss-2025a.lua")
        assert _staged_or_plain(env, f"Foo-1.0-foss-2025a.eb {opt}\n") == (0, 1), opt


def test_a_staged_line_records_that_it_ran_through_eb_staged_rebuild(
    tmp_path: Path,
) -> None:
    list_text = "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb\n"
    for code, status in (("0", "success"), ("1", "failed")):
        env = RunEnv.create(tmp_path / status, "[rebuild]\nstaged = true\n")
        env.install_module("Foo/1.0-foss-2025a.lua")
        out = env.go(list_text, {"STUB_STAGED_CODE": code})
        assert out.result is not None
        staged = out.result["lines"][0]
        assert staged["status"] == status, out.stderr
        assert "eb-staged-rebuild" in str(staged.get("note", "")), staged
        assert out.result["lines"][1]["status"] == "success"
        assert "note" not in out.result["lines"][1]


def test_a_rebuild_that_installs_its_module_ran_as_plain_eb(tmp_path: Path) -> None:
    for code, status, expected_exit in (("0", "success", 0), ("2", "failed", 1)):
        env = RunEnv.create(tmp_path / f"c_{code}", "[rebuild]\nstaged = true\n")
        out = env.go(
            "Foo-1.0-foss-2025a.eb --rebuild\n",
            {"STUB_EB_INSTALLS": "Foo/1.0-foss-2025a.lua", "STUB_EB_CODE": code},
        )
        assert out.code == expected_exit, out.stderr
        assert out.result is not None
        line = out.result["lines"][0]
        assert line["status"] == status, line
        assert line["exit_code"] == int(code), line
        assert "note" not in line, line
        assert env.calls("staged.calls") == []
        assert len(env.calls("eb.calls")) == 1


def test_target_can_override_staged(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    env.with_cpu_target("staged = false")
    env.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (0, 1)


def test_staged_rebuild_takes_the_ledger_config_of_its_target(tmp_path: Path) -> None:
    rebuild = '[rebuild]\nstaged = true\nledger_config = "/etc/eb/ledger.json"\n'
    env = RunEnv.create(tmp_path / "site", rebuild)
    env.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env, "Foo-1.0-foss-2025a.eb --rebuild\n") == (1, 0)
    assert " --ledger-config /etc/eb/ledger.json -- " in env.calls("staged.calls")[0]

    env2 = RunEnv.create(tmp_path / "target", rebuild)
    env2.with_cpu_target('ledger_config = "/etc/eb/ledger-cpu.json"')
    env2.install_module("Foo/1.0-foss-2025a.lua")
    assert _staged_or_plain(env2, "Foo-1.0-foss-2025a.eb --rebuild\n") == (1, 0)
    assert " --ledger-config /etc/eb/ledger-cpu.json -- " in env2.calls("staged.calls")[0]


def test_staged_rebuild_gets_the_target_roots(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path / "default", "[rebuild]\nstaged = true\n")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    c = env.calls("staged.calls")
    assert len(c) == 1
    assert f"--software {env.root}/install/software " in c[0]
    assert f"--modules {env.root}/install/modules " in c[0]

    env2 = RunEnv.create(tmp_path / "override", "[rebuild]\nstaged = true\n")
    r = str(env2.root)
    env2.with_cpu_target(
        f'software_root = "{r}/live/sw"\nmodules_root = "{r}/live/mod"'
    )
    env2.install_module("Foo/1.0-foss-2025a.lua")
    out = env2.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert env2.calls("staged.calls") == []

    m = env2.root / "live" / "mod" / "all" / "Foo"
    m.mkdir(parents=True)
    (m / "1.0-foss-2025a.lua").write_text("-- module\n", encoding="utf-8")
    out = env2.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    c = env2.calls("staged.calls")
    assert len(c) == 1
    assert f"--software {r}/live/sw " in c[0]
    assert f"--modules {r}/live/mod " in c[0]


def test_target_paths_reach_eb_and_eb_staged_rebuild(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    r = str(env.root)
    text = (
        env.site.read_text(encoding="utf-8")
        .replace(
            f'build_path = "{r}/build"',
            f'build_path = "{r}/build/{{target}}"\n'
            f'source_paths = ["{r}/sources/{{target}}", "{r}/sources"]',
        )
        .replace("staged = true", f'staged = true\nstate_root = "{r}/state/{{target}}"')
    )
    env.site.write_text(text, encoding="utf-8")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb\n")
    assert out.code == 0, out.stderr
    eb_env = env.file_text("env.build.Bar-2.0-foss-2025a")
    assert f"EASYBUILD_BUILDPATH={r}/build/cpu\n" in eb_env, eb_env
    assert f"EASYBUILD_SOURCEPATH={r}/sources/cpu:{r}/sources\n" in eb_env, eb_env
    assert f" --state-root {r}/state/cpu " in env.calls("staged.calls")[0]


def test_job_id_must_be_a_positive_integer_without_leading_zero(tmp_path: Path) -> None:
    for idx, bad in enumerate(("", "0123", "abc", "0", "12x")):
        env = RunEnv.create(tmp_path / f"bad_{idx}", RUN_ADMISSION)
        out = env.go(RUN_LIST, {"SLURM_JOB_ID": bad})
        assert out.code == 78, f"{bad!r}: {out.stderr}"
        assert env.calls("eb.calls") == []
        assert env.calls("eb-stack.calls") == []

    env = RunEnv.create(tmp_path / "good", RUN_ADMISSION)
    out = env.go(RUN_LIST, {"SLURM_JOB_ID": "987"})
    assert out.code == 0, out.stderr
    c = env.calls("eb-stack.calls")
    assert "--job 987" in c[0]
    assert "--footprint 500" in c[0]


def test_logs_go_under_stamp_and_target(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert out.result["run_id"] == "r1"
    log = out.result["lines"][0]["log"]
    assert "/logs/20260101_000000/cpu/" in log, log


def test_a_log_stamp_must_name_a_run_directory(tmp_path: Path) -> None:
    bad_stamps = (
        "",
        "2026-01-01",
        "20260101",
        "20261301_000000",
        "20260230_000000",
        "20260101_240000",
        "../20260101_000000",
        "20260101_000000/x",
    )
    for idx, bad in enumerate(bad_stamps):
        env = RunEnv.create(tmp_path / f"st_{idx}")
        out = env.go(RUN_LIST, extra=["--log-stamp", bad])
        assert out.code == 2, f"{bad!r}: {out.stderr}"
        assert "--log-stamp" in out.stderr, f"{bad!r}: {out.stderr}"
        assert env.calls("eb.calls") == []
        assert not (env.root / "20260101_000000").exists()


def test_rotate_counts_run_ages_in_utc(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[logs.rotate]\ncompress_after_days = 30\n")
    write_exec(
        env.stubs / "eb-keep-logs",
        _keep_logs_script('echo "$1 ${TZ:-unset}" >> "$STUB_DIR/keeplogs.tz"\n'),
    )
    out = env.go(RUN_LIST, {"TZ": "America/Los_Angeles"})
    assert out.code == 0, out.stderr
    assert env.calls("keeplogs.tz") == ["rotate UTC"]
    assert env.calls("keeplogs.help") == ["UTC"]


def test_a_run_skips_its_rotation_while_another_run_holds_the_log_root(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    r = str(env.root)
    lock = Path(f"{r}/logs/.eb-pipeline-rotate.lock")
    (env.root / "logs").mkdir()
    with LockHolder(lock, shared=True) as live:
        out = env.go(RUN_LIST)
        assert out.code == 0, out.stderr
        assert env.rotations() == []
        why = (
            f"another run under {r}/logs holds {lock}, live or rotating; "
            "the rotation is left to a run that ends alone"
        )
        assert out.result is not None
        logs = _result_phase(out.result, "logs")
        assert logs["status"] == "skipped"
        assert logs["note"] == why
        assert f"INFO [logs] cpu: rotation skipped: {why}\n" in out.stderr
        assert env.calls("keeplogs.help") == []
        live.release()

    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert out.result is not None
    logs = _result_phase(out.result, "logs")
    assert logs["status"] == "ok"
    assert "note" not in logs
    assert env.rotations() == [f"rotate {r}/logs --compress-after 3 --lock-timeout 0"]
    assert env.calls("keeplogs.help") == ["UTC"]


def test_a_run_waits_to_start_while_another_run_rotates(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    r = str(env.root)
    lock = env.root / "logs" / ".eb-pipeline-rotate.lock"
    (env.root / "logs").mkdir()
    rotating = hold_lock(lock, posix=False)
    proc = env.driver(RUN_LIST)
    try:
        _wait_until_lock_fd(proc, lock)
        assert proc.poll() is None, "the run ended"
        assert env.calls("eb.calls") == [], "a line started"
        rotating.close()
        out = env.finish(proc)
    finally:
        rotating.close()
        _kill_and_reap(proc)
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 2
    assert out.result is not None
    assert _result_phase(out.result, "logs")["status"] == "ok"
    assert f"INFO [logs] cpu: waiting: another run rotates and holds {r}/logs/.eb-pipeline-rotate.lock\n" in out.stderr


def test_a_signal_stops_a_run_that_waits_for_a_rotation(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    (env.root / "logs").mkdir()
    lock = env.root / "logs" / ".eb-pipeline-rotate.lock"
    rotating = hold_lock(lock, posix=False)
    proc = env.driver(RUN_LIST)
    try:
        _wait_until_lock_fd(proc, lock)
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        rotating.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert env.calls("eb.calls") == []
    assert out.result is not None
    assert out.result["interrupted_by"] == "SIGTERM"
    assert _result_phase(out.result, "logs")["status"] == "interrupted"


def test_a_signal_while_waiting_for_the_summary_lock_preserves_signal_exit(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    lock = env.root / "logs" / STAMP / ".summary.lock"
    lock.parent.mkdir(parents=True)
    held = hold_lock(lock, posix=False)
    proc = env.driver(RUN_LIST)
    try:
        _wait_until_lock_fd(proc, lock)
        proc.send_signal(signal.SIGTERM)
        held.close()
        out = env.finish(proc)
    finally:
        held.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert out.result is not None
    assert out.result["interrupted_by"] == "SIGTERM"
    assert out.result["exit_code"] == 143
    summary_path = env.root / "logs" / STAMP / "summary.json"
    assert summary_path.is_file()
    summary = json.loads(summary_path.read_text(encoding="utf-8"))
    target = _named(summary, "targets", "name", "cpu")
    assert target["interrupted_by"] == "SIGTERM"
    assert target["exit_code"] == 143


def test_two_targets_that_end_together_rotate_once(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    text = env.site.read_text(encoding="utf-8").replace(
        '[[targets]]\nname = "cpu"',
        '[[targets]]\nname = "cpu"\n[[targets]]\nname = "gpu"',
    )
    env.site.write_text(text, encoding="utf-8")
    write_exec(
        env.stubs / "eb",
        r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/eb.calls"
echo "$EB_PIPELINE_TARGET" >> "$D/eb.targets"
case "$EB_PIPELINE_TARGET" in
  cpu) other=gpu ;;
  *) other=cpu ;;
esac
printf 'x\n' > "$D/entered.$other" &
read _ < "$D/entered.$EB_PIPELINE_TARGET"
wait
exit 0
""",
    )
    write_exec(
        env.stubs / "eb-keep-logs",
        _keep_logs_script(
            r"""D="${STUB_DIR:?}"
[ -e "$D/rotating" ] && echo "$EB_PIPELINE_TARGET" >> "$D/keeplogs.overlap"
: > "$D/rotating"
me="$D/keeplogs.inflight.$EB_PIPELINE_TARGET"
: > "$me"
echo "$*" >> "$D/keeplogs.calls"
echo "$EB_PIPELINE_TARGET entered" >> "$D/keeplogs.wait"
rm -f "$D/rotating" "$me"
"""
        ),
    )
    for name in ("entered.cpu", "entered.gpu"):
        os.mkfifo(env.root / name, 0o600)
    list_path = env.root / "list.txt"
    list_path.write_text(RUN_LIST, encoding="utf-8")
    path_val = f"{env.stubs}:{os.environ.get('PATH', '')}"
    proc_env = clean_env(
        {"PATH": path_val, "STUB_DIR": str(env.root)},
        strip_eessi=True,
        strip_pipeline_vars=True,
    )
    kids: list[tuple[str, subprocess.Popen[bytes]]] = []
    try:
        for t in ("cpu", "gpu"):
            cmd = [
                str(bin_path("eb-pipeline")),
                "run",
                "--site",
                str(env.site),
                "--target",
                t,
                "--build-type",
                "production",
                "--run-id",
                f"r-{t}",
                "--log-stamp",
                STAMP,
                "--list",
                str(list_path),
                "--result",
                str(env.root / f"result-{t}.json"),
            ]
            kids.append(
                (
                    t,
                    subprocess.Popen(
                        cmd,
                        env=proc_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                    ),
                )
            )
        statuses: list[str] = []
        for t, kid in kids:
            _, err_b = kid.communicate(timeout=30.0)
            assert kid.returncode == 0, f"{t}: {err_b.decode('utf-8', errors='replace')}"
            res = json.loads((env.root / f"result-{t}.json").read_text(encoding="utf-8"))
            statuses.append(str(_result_phase(res, "logs")["status"]))
    finally:
        for _, kid in kids:
            _kill_and_reap(kid)

    assert sorted(statuses) == ["ok", "skipped"]
    assert len(env.rotations()) == 1, env.rotations()
    assert env.calls("keeplogs.overlap") == []
    waits = env.calls("keeplogs.wait")
    assert len(waits) > 0
    assert all(" timeout " not in w for w in waits), waits


def test_a_rotate_that_waits_out_the_lock_of_another_is_skipped(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    write_exec(env.stubs / "eb-keep-logs", _keep_logs_script(RUN_ROTATE_EXITS))
    r = str(env.root)
    out = env.go(RUN_LIST, {"STUB_ROTATE_EXIT": "75"})
    assert out.code == 0, out.stderr
    why = (
        f"eb-keep-logs rotate exited 75: another rotate holds "
        f"{r}/logs/.eb-keep-logs-rotate.lock, and this one changed nothing; "
        "the rotation is left to it"
    )
    assert out.result is not None
    logs = _result_phase(out.result, "logs")
    assert logs["status"] == "skipped"
    assert logs["exit_code"] == 75
    assert logs["note"] == why
    assert out.result["exit_code"] == 0
    assert f"INFO [logs] cpu: rotation skipped: {why}\n" in out.stderr
    assert "ERROR" not in out.stderr


def test_a_rotate_that_exits_otherwise_fails_the_run(tmp_path: Path) -> None:
    for code in (1, 2):
        env = RunEnv.create(tmp_path / f"c_{code}", RUN_ROTATE)
        write_exec(env.stubs / "eb-keep-logs", _keep_logs_script(RUN_ROTATE_EXITS))
        out = env.go(RUN_LIST, {"STUB_ROTATE_EXIT": str(code)})
        assert out.code == 1, f"{code}: {out.stderr}"
        msg = f"eb-keep-logs rotate exited {code}"
        assert out.result is not None
        logs = _result_phase(out.result, "logs")
        assert logs["status"] == "failed", code
        assert logs["exit_code"] == code, code
        assert logs["note"] == msg, code
        assert f"ERROR [logs] cpu: {msg}\n" in out.stderr


def test_a_run_leaves_its_rotation_at_once_to_a_rotate_that_holds_the_tree(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    write_exec(env.stubs / "eb-keep-logs", _keep_logs_script(RUN_ROTATE_LOCKS))
    (env.root / "logs").mkdir()
    r = str(env.root)
    rotating = hold_lock(env.root / "logs" / ".eb-keep-logs-rotate.lock", posix=False)
    try:
        out = env.go(RUN_LIST)
    finally:
        rotating.close()
    assert out.code == 0, out.stderr
    assert env.rotations() == [f"rotate {r}/logs --compress-after 3 --lock-timeout 0"]
    assert out.result is not None
    logs = _result_phase(out.result, "logs")
    assert logs["status"] == "skipped"
    assert logs["exit_code"] == 75


def test_an_eb_keep_logs_whose_help_lacks_lock_timeout_rotates_without_it(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    r = str(env.root)
    s = str(env.stubs)
    out = env.go(RUN_LIST, {"STUB_KEEP_LOGS_HELP": "none"})
    assert out.code == 0, out.stderr
    assert env.rotations() == [f"rotate {r}/logs --compress-after 3"]
    why = (
        f"no --lock-timeout for eb-keep-logs rotate: `{s}/eb-keep-logs --help` "
        "does not list it, as in eb-keep-logs 0.2.1, which takes no lock of its own"
    )
    assert out.result is not None
    logs = _result_phase(out.result, "logs")
    assert logs["status"] == "ok"
    assert logs["note"] == why
    assert f"INFO [logs] cpu: {why}\n" in out.stderr
    assert env.calls("keeplogs.help") == ["UTC"]


def test_a_help_that_fails_leaves_lock_timeout_out(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ROTATE)
    r = str(env.root)
    s = str(env.stubs)
    out = env.go(RUN_LIST, {"STUB_KEEP_LOGS_HELP": "fail"})
    assert out.code == 0, out.stderr
    assert env.rotations() == [f"rotate {r}/logs --compress-after 3"]
    assert out.result is not None
    logs = _result_phase(out.result, "logs")
    assert logs["status"] == "ok"
    assert (
        logs["note"]
        == f"no --lock-timeout for eb-keep-logs rotate: `{s}/eb-keep-logs --help` exited 1"
    )


def test_selection_filters_lines_and_records_them_apart_from_failures(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    env.with_cpu_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\n'
        'strip = true\nwhen_absent = "none"\n'
    )
    out = env.go(
        "Foo-1.0-foss-2025a.eb --only-targets=cpu,x --rebuild\n"
        "Bar-2.0-foss-2025a.eb --only-targets=x\n"
        "Baz-3.0-foss-2025a.eb\n"
    )
    assert out.code == 0, out.stderr
    c = env.calls("eb.calls")
    assert len(c) == 1, c
    assert c[0].startswith("Foo-1.0-foss-2025a.eb --rebuild"), c
    assert "--only-targets" not in c[0], c
    assert out.result is not None
    assert out.result["counts"]["success"] == 1
    assert "failed" not in out.result["counts"]
    d = out.result["deselected"]
    assert len(d) == 2
    assert d[0]["easyconfig"] == "Bar-2.0-foss-2025a.eb"
    assert d[1]["easyconfig"] == "Baz-3.0-foss-2025a.eb"
    assert len(out.result["lines"]) == 1


def test_selected_list_feeds_the_shard_planner(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    env.with_cpu_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\n'
        'strip = true\nwhen_absent = "none"\n'
    )
    out = env.go(
        "Foo-1.0-foss-2025a.eb --only-targets=cpu,x --rebuild\n"
        "Bar-2.0-foss-2025a.eb --only-targets=x\n"
        "Baz-3.0-foss-2025a.eb --only-targets=cpu\n"
        "Qux-1.0-foss-2025a.eb\n",
        {"STUB_SHARD": "fromlist"},
    )
    assert out.code == 0, out.stderr
    expected_list = "Foo-1.0-foss-2025a.eb --rebuild\nBaz-3.0-foss-2025a.eb\n"
    assert env.file_text("shard.listtext") == expected_list
    path = env.file_text("shard.listpath").strip()
    assert path.endswith("/selected-cpu.list"), path
    assert "/logs/" in path, path
    assert Path(path).read_text(encoding="utf-8") == expected_list
    assert len(env.calls("eb.calls")) == 2
    assert out.result is not None
    assert out.result["sharded"] is True
    assert out.result["counts"]["success"] == 2
    d = out.result["deselected"]
    assert len(d) == 2
    assert d[0]["easyconfig"] == "Bar-2.0-foss-2025a.eb"


def test_selected_list_atomically_replaces_prior_materialization(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    env.with_cpu_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\n'
        'strip = true\nwhen_absent = "none"\n'
    )
    selected = env.root / "logs" / STAMP / "cpu" / "selected-cpu.list"
    selected.parent.mkdir(parents=True)
    selected.write_text("stale partial bytes\n", encoding="utf-8")
    old_inode = os.stat(selected).st_ino
    out = env.go(
        "Foo-1.0-foss-2025a.eb --only-targets=cpu --rebuild\n",
        {"STUB_SHARD": "fromlist"},
    )
    assert out.code == 0, out.stderr
    assert selected.read_text(encoding="utf-8") == "Foo-1.0-foss-2025a.eb --rebuild\n"
    assert os.stat(selected).st_ino != old_inode


def test_run_can_reuse_a_saved_shard_plan(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    plan = env.root / "saved-shards"
    plan.mkdir()
    (plan / "plan.json").write_text(
        '{"prelude":{"file":null},"shards":['
        '{"name":"saved-01","file":"saved-01.list","inode_footprint":111},'
        '{"name":"saved-02","file":"saved-02.list","inode_footprint":222}]}',
        encoding="utf-8",
    )
    (plan / "saved-01.list").write_text("Foo-1.0-foss-2025a.eb\n", encoding="utf-8")
    (plan / "saved-02.list").write_text("Bar-2.0-foss-2025a.eb\n", encoding="utf-8")

    out = env.go(RUN_LIST, extra=["--shard-plan", str(plan)])
    assert out.code == 0, out.stderr
    stack = env.calls("eb-stack.calls")
    assert all(not line.startswith("shard ") for line in stack), stack
    assert sum(1 for line in stack if line.startswith("admit ")) == 2
    assert env.calls("eb.calls") == [
        f"Foo-1.0-foss-2025a.eb --tmp-logdir={env.root}/logs/{STAMP}/cpu/easybuild-logs/Foo-1.0-foss-2025a",
        f"Bar-2.0-foss-2025a.eb --tmp-logdir={env.root}/logs/{STAMP}/cpu/easybuild-logs/Bar-2.0-foss-2025a",
    ]
    assert out.result is not None
    assert out.result["sharded"] is True


def test_dry_run_and_plan_out_use_the_saved_shard_units(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    saved = env.root / "saved-shards"
    saved.mkdir()
    (saved / "plan.json").write_text(
        '{"shards":[{"name":"saved-01","file":"saved-01.list","inode_footprint":111}]}',
        encoding="utf-8",
    )
    (saved / "saved-01.list").write_text("Foo-1.0-foss-2025a.eb\n", encoding="utf-8")
    plan_out = env.root / "run-plan.json"
    out = env.go(
        RUN_LIST,
        extra=["--shard-plan", str(saved), "--plan-out", str(plan_out), "--dry-run"],
    )
    assert out.code == 0, out.stderr
    stdout_s = out.stdout.decode("utf-8")
    assert "Foo-1.0-foss-2025a.eb" in stdout_s, stdout_s
    assert "Bar-2.0-foss-2025a.eb" not in stdout_s, stdout_s
    assert "stack shard" not in stdout_s, stdout_s
    plan = json.loads(plan_out.read_text(encoding="utf-8"))
    build = _named(plan, "phases", "name", "build")
    builds = sum(
        1 for c in build["commands"] if str(c.get("name", "")).startswith("build:")
    )
    assert builds == 1, build


def test_selected_list_keeps_the_option_without_strip(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    env.with_cpu_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\nwhen_absent = "all"\n'
    )
    out = env.go(
        "Foo-1.0-foss-2025a.eb --only-targets=cpu\n"
        "Bar-2.0-foss-2025a.eb --only-targets=x\n"
        "Baz-3.0-foss-2025a.eb\n",
        {"STUB_SHARD": "fromlist"},
    )
    assert out.code == 0, out.stderr
    assert env.file_text("shard.listtext") == (
        "Foo-1.0-foss-2025a.eb --only-targets=cpu\nBaz-3.0-foss-2025a.eb\n"
    )


def test_an_easystack_reaches_the_shard_planner_as_build_list_lines(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    easystack = (
        REPO_ROOT / "tests" / "fixtures" / "eb-stack" / "stack-easystack.yml"
    ).read_text(encoding="utf-8")
    out = env.finish(
        env.driver_named("stack.yml", easystack, {"STUB_SHARD": "fromlist"})
    )
    assert out.code == 0, out.stderr
    expected = (
        "Autoconf-2.72-GCCcore-15.2.0.eb\n"
        "M4-1.4.20-GCCcore-15.2.0.eb\n"
        "Perl-5.42.0-GCCcore-15.2.0.eb\n"
        "pigz-2.8-GCCcore-15.2.0.eb --rebuild\n"
    )
    assert env.file_text("shard.listtext") == expected
    assert env.file_text("shard.listpath").strip().endswith(
        f"/logs/{STAMP}/cpu/easystack-cpu.list"
    )
    built = sorted(c.split(" --tmp-logdir=", 1)[0] for c in env.calls("eb.calls"))
    assert built == [
        "Autoconf-2.72-GCCcore-15.2.0.eb",
        "M4-1.4.20-GCCcore-15.2.0.eb",
        "Perl-5.42.0-GCCcore-15.2.0.eb",
        "pigz-2.8-GCCcore-15.2.0.eb --rebuild",
    ]


def test_each_job_builds_in_its_own_directory(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    local = env.with_job_dirs()
    jdir = local / "alice.4242"
    jdir.mkdir(parents=True, exist_ok=True)
    out = env.go("Foo-1.0-foss-2025a.eb\n")
    assert out.code == 0, out.stderr
    env_lines = env.file_text("env.build.Foo-1.0-foss-2025a").splitlines()
    for want in (
        f"EASYBUILD_BUILDPATH={jdir}/build",
        f"EASYBUILD_TMPDIR={jdir}/tmp",
        f"EB_PIPELINE_JOB_DIR={jdir}",
    ):
        assert want in env_lines, f"{want} not in {env_lines}"

    out = env.go("Baz-3.0-foss-2025a.eb\n", {"STUB_JOB_USER": ""})
    assert out.code == 1, out.stderr
    assert env.file_text("env.build.Baz-3.0-foss-2025a") == ""
    log_lines = env.file_text(
        f"logs/{STAMP}/cpu/Baz-3.0-foss-2025a.stdout.log"
    ).splitlines()
    want = (
        "eb-pipeline: filesystems.job_dir names {user}, and SLURM_JOB_USER "
        "does not give the user of job 4242"
    )
    assert want in log_lines, log_lines

    out = env.go("Bar-2.0-foss-2025a.eb\n", {"STUB_JOB_ID": "4343"})
    assert out.code == 1, out.stderr
    assert env.file_text("env.build.Bar-2.0-foss-2025a") == ""
    log_lines = env.file_text(
        f"logs/{STAMP}/cpu/Bar-2.0-foss-2025a.stdout.log"
    ).splitlines()
    want = (
        f"eb-pipeline: job 4343 has no directory {local}/alice.4343 "
        "that it can write to, which filesystems.job_dir names"
    )
    assert want in log_lines, log_lines


def test_run_with_slurm_job_dir_prolog_and_epilog(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    local = t.with_job_dirs(JOB_DIR_SRUN)
    ok = t.run("cpu", STAMP, SINGLE_LIST)
    assert ok.returncode == 0, ok.stderr
    assert not any(local.iterdir()) if local.exists() else True

    missing = t.run("cpu", STAMP, SINGLE_LIST, env={"STUB_NO_JOB_DIR": "build"})
    assert missing.returncode == 1, missing.stderr


def test_no_selection_shards_the_list_as_given(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n')
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    path = env.file_text("shard.listpath").strip()
    assert path.endswith("/list.txt"), path
    assert "selected-" not in path, path


def test_empty_selection_skips_the_shard_planner(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, f'[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n{RUN_ADMISSION}'
    )
    env.with_cpu_target(
        '[targets.select]\noption = "--only-targets"\nvalue = "cpu"\nwhen_absent = "none"\n'
    )
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("eb.calls") == []
    assert all(
        not l.startswith(("admit", "shard")) for l in env.calls("eb-stack.calls")
    )
    assert out.result is not None
    assert len(out.result["deselected"]) == 2


def test_route_wraps_cpu_units_with_args_env_and_digest(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.route_env("")
    out = env.go(RUN_LIST, {"STUB_SHARD": "cpu", "STUB_DIGEST": "abc123"})
    assert out.code == 0, out.stderr
    rc = env.calls("route.calls")
    assert len(rc) == 1, rc
    log = f"{env.root}/logs/{STAMP}/cpu/build"
    assert (
        f"--label x --runtime {env.stubs}/rt --rw {log} --tag cpu-build -- eb Pre-1.0-foss-2025a.eb"
        in rc[0]
    ), rc
    e = env.file_text("env.build.Pre-1.0-foss-2025a")
    assert "EB_PIPELINE_ROUTE_RECEIPT_DIGEST=abc123" in e, e
    assert f"ROUTE_MARK={log}" in e, e
    assert Path(log).is_dir()
    e_foo = env.file_text("env.build.Foo-1.0-foss-2025a")
    assert "ROUTE_MARK" not in e_foo, e_foo


def test_route_phases_add_the_sources_phase(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.route_env('phases = ["build", "sources"]')
    out = env.go(RUN_LIST, {"STUB_SHARD": "cpu", "STUB_DIGEST": "abc123"})
    assert out.code == 0, out.stderr
    rc = env.calls("route.calls")
    assert len(rc) == 3, rc
    assert "--tag cpu-sources -- eb Pre-1.0-foss-2025a.eb --robot" in rc[0]
    assert rc[0].endswith("--missing-modules")
    assert "--tag cpu-sources -- eb Pre-1.0-foss-2025a.eb --fetch" in rc[1]
    assert "--tag cpu-build" in rc[2]


def test_missing_receipt_digest_refuses_before_any_build(tmp_path: Path) -> None:
    for idx, val in enumerate((None, "")):
        env = RunEnv.create(tmp_path / f"miss_{idx}")
        env.route_env("")
        vars_map: dict[str, str | None] = {"STUB_SHARD": "cpu", "STUB_DIGEST": val}
        out = env.go(RUN_LIST, vars_map)
        assert out.code == 78, out.stderr
        assert env.calls("eb.calls") == []

    env = RunEnv.create(tmp_path / "no_cpu")
    env.route_env("")
    out = env.go(RUN_LIST, {"STUB_DIGEST": None})
    assert out.code == 0, out.stderr
    assert env.calls("route.calls") == []


def test_hardware_class_and_fetch_profile_reach_the_commands(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.with_cpu_target(
        '[targets.hardware]\nvendor_id = "v"\nmodel = 2\n'
        '[targets.cpu_hardware]\nvendor_id = "w"\nmodel = 4\n'
        '[targets.fetch_profile]\nmirror = "m"\n'
    )
    env.site.write_text(
        env.site.read_text(encoding="utf-8")
        + '\n[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n[sources]\n',
        encoding="utf-8",
    )
    out = env.go(RUN_LIST, {"STUB_SHARD": "cpu"})
    assert out.code == 0, out.stderr
    pre = env.file_text("env.fetch.Pre-1.0-foss-2025a")
    assert "EB_PIPELINE_HW_MODEL=4" in pre, pre
    assert 'EB_PIPELINE_FETCH_PROFILE={"mirror":"m"}' in pre, pre
    foo = env.file_text("env.build.Foo-1.0-foss-2025a")
    assert "EB_PIPELINE_HW_MODEL=2" in foo, foo
    assert "EB_PIPELINE_HW_VENDOR_ID=v" in foo, foo
    assert "FETCH_PROFILE" not in foo, foo


def test_split_install_vars_reach_the_build(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    text = env.site.read_text(encoding="utf-8").replace(
        "install_root =",
        'export_install_vars = "split"\nread_only_installdir = true\n'
        'read_only_installdir_value = "True"\ninstall_root =',
    )
    env.site.write_text(text, encoding="utf-8")
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    e = env.file_text("env.build.Foo-1.0-foss-2025a")
    assert f"EASYBUILD_INSTALLPATH_SOFTWARE={env.root}/install/software" in e, e
    assert f"EASYBUILD_INSTALLPATH_MODULES={env.root}/install/modules" in e, e
    assert "EASYBUILD_INSTALLPATH=" not in e, e
    assert "EASYBUILD_READ_ONLY_INSTALLDIR=True" in e, e


def test_a_command_that_runs_eb_pipeline_reads_the_site_file_of_the_run(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    (env.root / "list.txt").write_text(SINGLE_LIST, encoding="utf-8")
    path_val = f"{env.stubs}:{os.environ.get('PATH', '')}"
    res = run_bin(
        "eb-pipeline",
        [
            "run",
            "--site",
            "site.toml",
            "--list",
            "list.txt",
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            STAMP,
        ],
        cwd=env.root,
        env={
            "PATH": path_val,
            "STUB_DIR": str(env.root),
            "STUB_EB_PIPELINE": str(bin_path("eb-pipeline")),
            "EB_PIPELINE_SITE": None,
            "EB_PIPELINE_SITE_NAME": None,
        },
        strip_eessi=True,
        strip_pipeline_vars=True,
    )
    assert res.returncode == 0, res.stderr
    e_lines = env.file_text("env.build.Foo-1.0-foss-2025a").splitlines()
    site_file = env.root.resolve() / "site.toml"
    assert f"EB_PIPELINE_SITE={site_file}" in e_lines, e_lines
    assert "EB_PIPELINE_SITE_NAME=t" in e_lines, e_lines
    assert env.file_text("targets.Foo-1.0-foss-2025a") == "cpu\n"


def test_the_module_wrapper_loads_each_name_as_written(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    r = str(env.root)
    (env.root / "mods").mkdir()
    (env.root / "mods" / "Example-1.0.lua").write_text("", encoding="utf-8")
    pattern = f"{r}/mods/Example*"
    env.with_modules("", [pattern, "Other/2.0"])
    out = env.go(SINGLE_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("module.calls") == [
        "purge",
        f"load {pattern}",
        "load Other/2.0",
    ]
    assert len(env.calls("eb.calls")) == 1


def test_installed_modules_dirs_come_from_the_environment_at_run_time(
    tmp_path: Path,
) -> None:
    site_extra = (
        '[shards]\ncount = 2\neasyconfigs = ["/opt/ec"]\n'
        'installed_modules_dirs = ["@ROOT@/m"]\n'
        'installed_modules_dirs_from_env = ["STUB_MODS", "STUB_MODS2"]\n'
    )
    env = RunEnv.create(tmp_path / "ok", site_extra)
    r = env.rooted()
    for d in ("m", "a/x", "a/y"):
        (env.root / d).mkdir(parents=True)
    mods = f"{r}/a/x:{r}/a/y"
    out = env.go(RUN_LIST, {"STUB_MODS": mods, "STUB_MODS2": ""})
    assert out.code == 0, out.stderr
    c = env.calls("eb-stack.calls")
    assert (
        f"--installed-modules-dir {r}/m --installed-modules-dir {r}/a/x "
        f"--installed-modules-dir {r}/a/y"
        in c[0]
    ), c
    assert "STUB_MODS" not in c[0], c

    env2 = RunEnv.create(tmp_path / "unset", site_extra)
    env2.rooted()
    out = env2.go(RUN_LIST, {"STUB_MODS": "/a/x", "STUB_MODS2": None})
    assert out.code == 78, out.stderr
    assert env2.calls("eb-stack.calls") == []
    assert env2.calls("eb.calls") == []


def test_shard_robot_paths_come_from_the_environment_at_run_time(
    tmp_path: Path,
) -> None:
    site_extra = (
        '[shards]\ncount = 2\n'
        'easyconfigs_from_env = ["STUB_ROBOT_REVERSED"]\n'
        'easyconfigs_repo = "/opt/easyconfigs.git"\n'
        'build_robot_paths_from_env = ["STUB_ROBOT"]\n'
    )
    env = RunEnv.create(tmp_path / "ok", site_extra)
    env.rooted()
    out = env.go(
        RUN_LIST,
        {
            "STUB_ROBOT_REVERSED": "/opt/site:/opt/upstream",
            "STUB_ROBOT": "/opt/upstream:/opt/site",
        },
    )
    assert out.code == 0, out.stderr
    c = env.calls("eb-stack.calls")
    assert (
        "--easyconfigs /opt/site --easyconfigs /opt/upstream "
        "--easyconfigs-repo /opt/easyconfigs.git --materialize "
        "--build-robot-path /opt/upstream --build-robot-path /opt/site"
        in c[0]
    ), c

    env2 = RunEnv.create(tmp_path / "unset", site_extra)
    env2.rooted()
    out = env2.go(RUN_LIST, {"STUB_ROBOT_REVERSED": "/opt/site", "STUB_ROBOT": None})
    assert out.code == 78, out.stderr
    assert "shards.build_robot_paths_from_env: STUB_ROBOT is unset" in out.stderr
    assert env2.calls("eb-stack.calls") == []


def test_a_clean_build_runs_the_check_command(tmp_path: Path) -> None:
    env = _setup_check(tmp_path, '[checks]\ncommand = "CHECKBIN -c /opt/checks"\n')
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("check.calls") == ["-c /opt/checks"]
    assert out.result is not None
    assert _phase_status(out.result, "checks") == "ok"
    recorded = env.file_text("check.env")
    assert "EB_PIPELINE_CHECK_STAGED=0\n" in recorded, recorded
    assert "EB_PIPELINE_CHECK_RUN_ID=r1\n" in recorded, recorded
    assert "EB_PIPELINE_CHECK_SOFTWARE=" in recorded, recorded
    assert "EB_PIPELINE_CHECK_MODULES=" in recorded, recorded


def test_a_failed_check_fails_the_run_and_skips_caches(tmp_path: Path) -> None:
    env = _setup_check(
        tmp_path,
        '[checks]\ncommand = "CHECKBIN"\n[caches]\ncommand = "CACHEBIN"\n'
        '[[caches.targets]]\ntarget = "cpu"\nconfig = "/opt/c"\n',
    )
    cache = write_exec(env.stubs / "cache", RUN_CACHE_STUB)
    text = env.site.read_text(encoding="utf-8").replace("CACHEBIN", str(cache))
    env.site.write_text(text, encoding="utf-8")
    out = env.go(RUN_LIST, {"STUB_CHECK_CODE": "7"})
    assert out.code == 1, out.stderr
    assert env.calls("cache.calls") == []
    assert out.result is not None
    assert _phase_status(out.result, "checks") == "failed"
    assert _result_phase(out.result, "checks")["exit_code"] == 7
    assert _phase_status(out.result, "caches") == "skipped"


def test_sigterm_during_the_check_command_records_the_phase_once(tmp_path: Path) -> None:
    env = _setup_check(tmp_path, '[checks]\ncommand = "CHECKBIN"\n')
    ready = ReadyFifo(env.root / "ready.fifo")
    proc = env.driver(
        RUN_LIST, {"STUB_CHECK_SLEEP": "1", "STUB_READY_FIFO": str(ready.path)}
    )
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        ready.close()
        _kill_and_reap(proc)
    assert out.code == 143, out.stderr
    assert out.result is not None
    assert out.result["exit_code"] == 143
    assert out.result["interrupted_by"] == "SIGTERM"
    checks = [p for p in out.result["phases"] if p["name"] == "checks"]
    assert len(checks) == 1, checks
    assert checks[0]["status"] == "interrupted"


def test_a_failed_build_does_not_run_the_check(tmp_path: Path) -> None:
    env = _setup_check(tmp_path, '[checks]\ncommand = "CHECKBIN"\n')
    out = env.go(SINGLE_LIST, {"STUB_EB_FAIL": "Foo-1.0-foss-2025a"})
    assert out.code == 1, out.stderr
    assert env.calls("check.calls") == []
    assert out.result is not None
    assert _phase_status(out.result, "checks") == "skipped"


def test_staged_checks_run_only_after_a_staged_rebuild(tmp_path: Path) -> None:
    env = _setup_check(
        tmp_path,
        '[rebuild]\nstaged = true\n[checks]\ncommand = "CHECKBIN"\nwhen = "staged"\n',
    )
    out = env.go(SINGLE_LIST)
    assert out.code == 0, out.stderr
    assert env.calls("check.calls") == []
    assert out.result is not None
    assert _phase_status(out.result, "checks") == "not configured"

    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert len(env.calls("staged.calls")) == 1
    assert len(env.calls("check.calls")) == 1
    assert "EB_PIPELINE_CHECK_STAGED=1\n" in env.file_text("check.env")


def test_licence_apply_runs_after_every_licensed_line_whatever_its_result(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    env.with_licences()
    out = env.go(
        "VASP6-6.5.1-foss-2025a.eb --try-amend=x\n"
        "VASP6-6.6.1-foss-2025a.eb\n"
        "Exempt-1.0.eb\n"
        "Foo-1.0-foss-2025a.eb\n",
        {"STUB_EB_FAIL": "VASP6-6.6.1-foss-2025a"},
    )
    assert out.code == 1, out.stderr
    assert env.calls("apply.calls") == [
        "VASP6-6.5.1-foss-2025a.eb status=success exit=0 group=vasp6 options=--try-amend=x",
        "VASP6-6.6.1-foss-2025a.eb status=failed exit=1 group=none options=",
        "Exempt-1.0.eb status=success exit=0 group=none options=",
    ]
    assert out.result is not None
    lines = out.result["lines"]
    assert lines[0]["status"] == "success"
    assert lines[1]["status"] == "failed"
    assert lines[3]["status"] == "success"


def test_a_licence_apply_that_fails_fails_its_line(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    env.with_licences()
    out = env.go(
        "VASP6-6.5.1-foss-2025a.eb\nFoo-1.0-foss-2025a.eb\n",
        {"STUB_APPLY_CODE": "3"},
    )
    assert out.code == 1, out.stderr
    assert out.result is not None
    lines = out.result["lines"]
    assert lines[0]["status"] == "failed"
    assert lines[0]["exit_code"] == 0
    assert "licences.apply exited 3" in lines[0]["note"]
    assert lines[1]["status"] == "success"
    assert "licences.apply exited 3" in out.stderr


def test_a_line_outside_the_list_policy_refuses_the_run_before_any_command(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path, '[list]\nallowed_options = ["--rebuild"]\neasyconfig_trees = []\n'
    )
    out = env.go(
        "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb --hooks=/tmp/h.py\n"
    )
    assert out.code == 78, out.stderr
    assert (
        "build list line `Bar-2.0-foss-2025a.eb --hooks=/tmp/h.py`: "
        "option `--hooks` is not in list.allowed_options"
        in out.stderr
    )
    assert env.calls("eb.calls") == []
    assert out.result is not None and out.result["exit_code"] == 78

    out = env.go("/tmp/Foo-1.0-foss-2025a.eb\n")
    assert out.code == 78, out.stderr
    assert (
        "easyconfig `/tmp/Foo-1.0-foss-2025a.eb` is neither a file name "
        "nor a path under list.easyconfig_trees"
        in out.stderr
    )
    assert env.calls("eb.calls") == []

    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert len(env.calls("eb.calls")) == 1


def test_without_the_list_table_a_line_reaches_eb_as_written(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go("Foo-1.0-foss-2025a.eb --hooks=/tmp/h.py --robot /tmp\n")
    assert out.code == 0, out.stderr
    eb = env.calls("eb.calls")
    assert len(eb) == 1
    assert eb[0].startswith("Foo-1.0-foss-2025a.eb --hooks=/tmp/h.py --robot /tmp")
    assert out.result is not None and out.result["lines"][0]["status"] == "success"


def test_a_required_module_that_an_exit_0_left_missing_fails_the_line(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, "[list]\nrequire_module = true\n")
    out = env.go(SINGLE_LIST)
    assert out.code == 1, out.stderr
    assert out.result is not None
    line = out.result["lines"][0]
    assert line["status"] == "failed"
    assert line["exit_code"] == 0
    note = line["note"]
    assert (
        "left no module file" in note
        and "install/modules/all/Foo/1.0-foss-2025a[.lua]" in note
        and "list.require_module" in note
    ), note
    assert (
        "ERROR [build] cpu: Foo-1.0-foss-2025a: failed: exited 0 and left no module file"
        in out.stderr
    )

    out = env.go(SINGLE_LIST, {"STUB_EB_INSTALLS": "Foo/1.0-foss-2025a.lua"})
    assert out.code == 0, out.stderr
    assert out.result is not None and out.result["lines"][0]["status"] == "success"


def test_grouped_cpu_prerequisites_waves_share_one_slurm_allocation(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    srun_stub = write_exec(
        env.stubs / "srun",
        r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/srun.calls"
while [ $# -gt 0 ]; do
  case "$1" in
    --*=*) shift ;;
    -*) shift; [ $# -gt 0 ] && shift ;;
    *) break ;;
  esac
done
exec "$@"
""",
    )
    sp = env.root / "shard-plan"
    sp.mkdir()
    (sp / "cpu-prerequisites.list").write_text(
        "Alpha-1.0-foss-2025a.eb\n"
        "Beta-1.0-foss-2025a.eb\n"
        "Gamma-1.0-foss-2025a.eb\n"
        "Delta-1.0-foss-2025a.eb\n",
        encoding="utf-8",
    )
    (sp / "shard-01.list").write_text("App-1.0-foss-2025a.eb\n", encoding="utf-8")
    (sp / "plan.json").write_text(
        json.dumps(
            {
                "cpu_prerequisites": {
                    "file": "cpu-prerequisites.list",
                    "inode_footprint": 40,
                    "waves": [
                        {
                            "index": 0,
                            "line_indices": [0, 1, 2],
                            "modules": [
                                "Alpha/1.0-foss-2025a",
                                "Beta/1.0-foss-2025a",
                                "Gamma/1.0-foss-2025a",
                            ],
                        },
                        {
                            "index": 1,
                            "line_indices": [3],
                            "modules": ["Delta/1.0-foss-2025a"],
                        },
                    ],
                },
                "prelude": {"file": None},
                "shards": [
                    {
                        "name": "shard-01",
                        "file": "shard-01.list",
                        "inode_footprint": 10,
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    base_toml = env.site.read_text(encoding="utf-8")
    path_val = f"{env.stubs}:{os.environ.get('PATH', '')}"
    list_path = env.root / "list.txt"
    list_path.write_text("App-1.0-foss-2025a.eb\n", encoding="utf-8")

    def write_slurm_site(batching: str, concurrency: int) -> None:
        toml = base_toml.replace(
            'kind = "local"', f'kind = "slurm"\nlaunch = "{srun_stub}"'
        )
        toml += (
            f'\n[shards]\ncount = 2\neasyconfigs = ["{env.root}/ec"]\n'
            f'lift_cpu_prerequisites = true\nprelude_batching = "{batching}"\n'
            f"prelude_concurrency = {concurrency}\n"
        )
        env.site.write_text(toml, encoding="utf-8")

    def run_case(
        run_id: str,
        stamp: str,
        res_name: str,
        extra_env: Mapping[str, str | None] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], Path]:
        res_path = env.root / res_name
        merged: dict[str, str | None] = {"STUB_DIR": str(env.root), "PATH": path_val}
        if extra_env:
            merged.update(extra_env)
        proc = run_bin(
            "eb-pipeline",
            [
                "run",
                "--site",
                str(env.site),
                "--list",
                str(list_path),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--run-id",
                run_id,
                "--log-stamp",
                stamp,
                "--shard-plan",
                str(sp),
                "--result",
                str(res_path),
            ],
            env=merged,
        )
        return proc, res_path

    # 1) waves mode: 3 srun allocations (Wave 0 batch + Wave 1 + shard-01)
    write_slurm_site("waves", 1)
    out, res_waves = run_case("rwaves", "20260101_000001", "result-waves.json")
    assert out.returncode == 0, out.stderr
    build_sruns = [c for c in env.calls("srun.calls") if "-build" in c]
    assert len(build_sruns) == 3, build_sruns
    res = json.loads(res_waves.read_text(encoding="utf-8"))
    assert len(res["lines"]) == 5
    for line in res["lines"]:
        assert line["status"] == "success", line
        assert Path(line["log"]).is_file(), line

    # 2) unit mode with prelude_concurrency = 2: 2 srun allocations + wave barrier
    (env.root / "srun.calls").unlink(missing_ok=True)
    (env.root / "eb.calls").unlink(missing_ok=True)
    write_slurm_site("unit", 2)
    out, _ = run_case(
        "runit", "20260101_000002", "result-unit.json", {"EASYBUILD_PARALLEL": "8"}
    )
    assert out.returncode == 0, out.stderr
    build_sruns = [c for c in env.calls("srun.calls") if "-build" in c]
    assert len(build_sruns) == 2, build_sruns
    eb_order = env.calls("eb.calls")
    delta_pos = next(i for i, c in enumerate(eb_order) if c.startswith("Delta-1.0"))
    for wave0 in ("Alpha-1.0", "Beta-1.0", "Gamma-1.0"):
        pos = next(i for i, c in enumerate(eb_order) if c.startswith(wave0))
        assert pos < delta_pos, f"wave barrier violated: {eb_order}"

    # 3) Failure inside a grouped wave records exact per-line failure and triggers keep_failed
    for name in ("srun.calls", "eb.calls", "keeplogs.calls"):
        (env.root / name).unlink(missing_ok=True)
    write_slurm_site("waves", 1)
    out, res_fail = run_case(
        "rfail",
        "20260101_000003",
        "result-fail.json",
        {"STUB_EB_FAIL": "Beta-1.0-foss-2025a"},
    )
    assert out.returncode == 1
    rf = json.loads(res_fail.read_text(encoding="utf-8"))
    by_ec = {l["easyconfig"]: l for l in rf["lines"]}
    assert by_ec["Alpha-1.0-foss-2025a.eb"]["status"] == "success"
    assert by_ec["Beta-1.0-foss-2025a.eb"]["status"] == "failed"
    assert by_ec["Beta-1.0-foss-2025a.eb"]["exit_code"] == 1
    assert by_ec["Gamma-1.0-foss-2025a.eb"]["status"] == "success"
    kl = env.calls("keeplogs.calls")
    assert any("failed 1 Beta-1.0-foss-2025a" in c for c in kl), kl

    # 4) Legacy line mode: 5 build srun allocations
    (env.root / "srun.calls").unlink(missing_ok=True)
    write_slurm_site("line", 1)
    out, _ = run_case("rline", "20260101_000004", "result-line.json")
    assert out.returncode == 0, out.stderr
    build_sruns = [c for c in env.calls("srun.calls") if "-build" in c]
    assert len(build_sruns) == 5, build_sruns


def _anchor_stubs(env: RunEnv, state: str) -> Path:
    calls = env.root / "slurm.calls"
    write_exec(
        env.stubs / "sbatch",
        f'#!/bin/sh\necho "sbatch $*" >> {calls}\ncat > {env.root}/anchor.script\necho "77;cluster"\n',
    )
    write_exec(
        env.stubs / "squeue",
        f'#!/bin/sh\necho "squeue $*" >> {calls}\necho {state}\n',
    )
    write_exec(env.stubs / "scancel", f'#!/bin/sh\necho "scancel $*" >> {calls}\n')
    named = (
        "[scheduler]\n"
        f'sbatch = "{env.stubs}/sbatch"\n'
        f'squeue = "{env.stubs}/squeue"\n'
        f'scancel = "{env.stubs}/scancel"\n'
    )
    text = env.site.read_text(encoding="utf-8")
    if named not in text:
        env.site.write_text(text.replace("[scheduler]\n", named, 1), encoding="utf-8")
    return calls


def test_the_environment_table_refuses_or_drops_before_anything_starts(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path,
        '[environment]\nrefuse = ["EBP_TEST_INJECT"]\ndrop = ["EBP_TEST_DROP"]\n',
    )
    out = env.go(RUN_LIST, {"EBP_TEST_INJECT": "1"})
    assert out.code == 78, out.stderr
    assert "EBP_TEST_INJECT is set" in out.stderr
    assert out.result is None
    assert env.calls("eb.calls") == []
    out = env.go(RUN_LIST, {"EBP_TEST_INJECT": "", "EBP_TEST_DROP": "x"})
    assert out.code == 0, out.stderr
    assert "dropping the inherited EBP_TEST_DROP (x)" in out.stderr


def test_a_named_environment_is_all_the_commands_of_a_run_see(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path,
        '[environment]\nkeep = ["PATH", "STUB_DIR", "SLURM_JOB_ID"]\n'
        '[environment.set]\nMODULEPATH = "/site/modules"\n',
    )
    dump = env.root / "eb.env"
    text = (env.stubs / "eb").read_text(encoding="utf-8")
    write_exec(env.stubs / "eb", text.replace("\n", f"\nenv >> {dump}\n", 1))
    out = env.go(RUN_LIST, {"EBP_TEST_LEAK": "1", "MODULEPATH": "/inherited"})
    assert out.code == 0, out.stderr
    assert "environment named by the site file: 3 kept, 1 set" in out.stderr
    seen = dump.read_text(encoding="utf-8")
    names = [line.split("=", 1)[0] for line in seen.splitlines()]
    assert "MODULEPATH=/site/modules" in seen.splitlines(), seen
    assert "/inherited" not in seen
    assert "EBP_TEST_LEAK" not in names
    assert "STUB_DIR" in names


def test_a_kept_variable_the_site_also_refuses_is_invalid_input(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path, '[environment]\nrefuse = ["LD_PRELOAD"]\nkeep = ["LD_PRELOAD"]\n'
    )
    out = env.go(RUN_LIST)
    assert out.code == 2, out.stderr
    assert "environment.keep: `LD_PRELOAD` is in environment.refuse" in out.stderr


def test_the_summary_gets_one_row_per_line_of_the_result(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    summary = env.root / "summary.log"
    summary.write_text("earlier\n", encoding="utf-8")
    out = env.go(RUN_LIST, extra=["--summary", str(summary)])
    assert out.code == 0, out.stderr
    rows = summary.read_text(encoding="utf-8").splitlines()
    assert len(rows) == 3, rows
    assert rows[0] == "earlier"
    for row in rows[1:]:
        assert row.endswith(" SUCCESS"), row
        assert row.find(" SUCCESS") == 60, row


def test_a_run_refused_before_it_writes_a_result_appends_no_earlier_rows(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, '[environment]\nrefuse = ["EBP_TEST_INJECT"]\n')
    summary = env.root / "summary.log"
    out = env.go(RUN_LIST, extra=["--summary", str(summary)])
    assert out.code == 0, out.stderr
    first = summary.read_text(encoding="utf-8")
    assert len(first.splitlines()) == 2, first
    out = env.go(RUN_LIST, {"EBP_TEST_INJECT": "1"}, extra=["--summary", str(summary)])
    assert out.code == 78, out.stderr
    assert out.result is not None
    assert summary.read_text(encoding="utf-8") == first


def test_a_failed_gate_refuses_the_run_with_78_before_anything_starts(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path)
    summary = env.root / "summary.log"
    for gate in ("--check-built-sources", "--check-licences"):
        out = env.go(RUN_LIST, extra=[gate, "--summary", str(summary)])
        assert out.code == 78, f"{gate}: {out.stderr}"
        assert "the run is refused" in out.stderr, gate
        assert out.result is None, gate
        assert env.calls("eb.calls") == [], gate
    assert not summary.exists()


def test_the_admission_anchor_is_held_for_the_run_and_cancelled_after(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION + 'anchor = ["-p", "short", "-t", "1:00:00"]\n')
    calls = _anchor_stubs(env, "RUNNING")
    out = env.go(RUN_LIST)
    lines = calls.read_text(encoding="utf-8").splitlines()
    assert lines[0] == (
        "sbatch --parsable -p short -t 1:00:00 --job-name=r1-cpu-admission --output=/dev/null"
    ), out.stderr
    assert lines[-1] == "scancel 77"
    script = (env.root / "anchor.script").read_text(encoding="utf-8")
    assert script == f"#!{os.path.realpath(bin_path('eb-pipeline'))} anchor-hold\n", script
    assert "anchor job 77 holds" in out.stderr


def test_an_anchor_job_that_ends_before_it_runs_refuses_the_run_and_is_cancelled(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION + 'anchor = ["-p", "short"]\n')
    for state, why in (("", "is gone, not running"), ("FAILED", "is FAILED, not running")):
        slurm = _anchor_stubs(env, state)
        slurm.unlink(missing_ok=True)
        out = env.go(RUN_LIST)
        assert out.code == 78, f"{state}: {out.stderr}"
        assert why in out.stderr, state
        assert slurm.read_text(encoding="utf-8").splitlines()[-1] == "scancel 77"
        assert env.calls("eb.calls") == []


def test_an_anchor_job_that_does_not_start_in_time_refuses_the_run_and_is_cancelled(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path,
        RUN_ADMISSION + 'anchor = ["-p", "short"]\nanchor_wait_seconds = 0\n',
    )
    slurm = _anchor_stubs(env, "PENDING")
    out = env.go(RUN_LIST)
    assert out.code == 78, out.stderr
    assert "job 77 did not start within 0 seconds" in out.stderr
    assert slurm.read_text(encoding="utf-8").splitlines()[-1] == "scancel 77"
    assert env.calls("eb.calls") == []


def test_a_signalled_run_cancels_its_anchor_job(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION + 'anchor = ["-p", "short"]\n')
    slurm = _anchor_stubs(env, "RUNNING")
    ready = ReadyFifo(env.root / "ready.fifo")
    proc = env.driver(
        RUN_LIST, {"STUB_EB_SLEEP": "1", "STUB_READY_FIFO": str(ready.path)}
    )
    try:
        ready.wait()
        proc.send_signal(signal.SIGTERM)
        out = env.finish(proc)
    finally:
        ready.close()
        _kill_and_reap(proc)
    assert out.code == 143
    assert slurm.read_text(encoding="utf-8").splitlines()[-1] == "scancel 77"


def test_an_eessi_site_install_stages_into_the_tree_eessi_extend_names(
    tmp_path: Path,
) -> None:
    env = RunEnv.create(
        tmp_path, "[rebuild]\nstaged = true\n\n[modules.eessi]\nsite_install = true\n"
    )
    eessi = f"{env.root}/eessi/versions/2026.06/software/linux/x86_64/amd/zen4"
    lmod = env.root / "lmod"
    write_exec(
        lmod,
        "#!/bin/sh\n"
        'shift\n'
        'echo "$*" >> "$STUB_DIR/module.calls"\n'
        'case "$*" in\n'
        '  "load EESSI-extend/2026.06-easybuild") '
        f"echo '{{\"env\":{{\"EASYBUILD_INSTALLPATH\":\"{eessi}\"}},\"unset\":{{}},\"_mlstatus\":true}}' ;;\n"
        "  *) echo '{\"env\":{},\"unset\":{},\"_mlstatus\":true}' ;;\n"
        "esac\n",
    )
    text = env.site.read_text(encoding="utf-8").replace(
        "[modules]\ninit = []",
        "[modules]\n"
        f'lmod_cmd = "{lmod}"\n'
        'init = ["EESSI/2026.06", "EESSI-extend/2026.06-easybuild"]',
    )
    env.site.write_text(text, encoding="utf-8")
    env.install_module("Foo/1.0-foss-2025a.lua")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert env.calls("staged.calls") == []
    assert "<EASYBUILD_INSTALLPATH>/modules/all/Foo/1.0-foss-2025a" in out.stderr
    module = Path(eessi) / "modules" / "all" / "Foo"
    module.mkdir(parents=True)
    Path(eessi, "software").mkdir(parents=True)
    (module / "1.0-foss-2025a.lua").write_text("-- module\n", encoding="utf-8")
    out = env.go("Foo-1.0-foss-2025a.eb --rebuild\n")
    assert out.code == 0, out.stderr
    calls = env.calls("staged.calls")
    assert len(calls) == 1, calls
    phys = os.path.realpath(eessi)
    assert f"--software {phys}/software " in calls[0], calls
    assert f"--modules {phys}/modules " in calls[0], calls


def test_exec_cache_runs_the_cache_command_as_a_run_does(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path,
        '[caches]\ncommand = "CACHEBIN"\n[[caches.targets]]\ntarget = "cpu"\nconfig = "/opt/c"\n',
    )
    cache = write_exec(
        env.stubs / "cache",
        '#!/bin/sh\n'
        'echo "$EB_PIPELINE_CACHE_CONFIG $EB_PIPELINE_RUN_ID $EB_PIPELINE_TARGET" '
        '>> "${STUB_DIR:?}/cache.calls"\n'
        "echo cache-output\n",
    )
    text = env.site.read_text(encoding="utf-8").replace("CACHEBIN", str(cache))
    env.site.write_text(text, encoding="utf-8")
    log = env.root / "reconcile.log"

    def exec_cache() -> subprocess.CompletedProcess[str]:
        return run_bin(
            "eb-pipeline",
            [
                "exec",
                "cache",
                "--site",
                str(env.site),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--run-id",
                "r1-reconcile",
                "--log",
                str(log),
            ],
            env={"PATH": f"{env.stubs}:{os.environ.get('PATH', '')}", "STUB_DIR": str(env.root)},
        )

    out = exec_cache()
    assert out.returncode == 0, out.stderr
    assert env.calls("cache.calls") == ["/opt/c r1-reconcile cpu"]
    assert "cache-output" in log.read_text(encoding="utf-8")
    write_exec(cache, "#!/bin/sh\nexit 4\n")
    failed = exec_cache()
    assert failed.returncode == 4
    assert "cache command exited 4" in failed.stderr


def test_exec_cache_without_a_cache_entry_runs_nothing(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    log = env.root / "reconcile.log"
    out = run_bin(
        "eb-pipeline",
        [
            "exec",
            "cache",
            "--site",
            str(env.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "r1-reconcile",
            "--log",
            str(log),
        ],
        env={"PATH": f"{env.stubs}:{os.environ.get('PATH', '')}", "STUB_DIR": str(env.root)},
    )
    assert out.returncode == 0, out.stderr
    assert not log.exists()


def test_a_build_type_refuses_a_line_that_names_its_own_destination(tmp_path: Path) -> None:
    env = RunEnv.create(
        tmp_path,
        '[build_types.production]\nrefuse_options = ["--installp*"]\n'
        'refuse_easyconfigs = ["Bar-*.eb"]\n',
    )
    for list_text in (
        "Foo-1.0-foss-2025a.eb --installpath=/elsewhere\n",
        "Foo-1.0-foss-2025a.eb --installp /elsewhere\n",
        "Bar-2.0.eb\n",
    ):
        (env.root / "eb.calls").unlink(missing_ok=True)
        out = env.go(list_text)
        assert out.code == 78, f"{list_text}: {out.stderr}"
        assert "a production build refuses this line" in out.stderr
        assert env.calls("eb.calls") == []
    out = env.go(SINGLE_LIST)
    assert out.code == 0, out.stderr


def test_the_anchor_program_waits_until_it_is_signalled() -> None:
    proc = subprocess.Popen(
        [bin_path("eb-pipeline"), "anchor-hold", "/nonexistent/script"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        time.sleep(0.3)
        assert proc.poll() is None, "anchor-hold ended by itself"
        proc.send_signal(signal.SIGTERM)
        code = proc.wait(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)
    assert code != 0


def test_an_anchor_without_its_slurm_programs_is_refused_by_check(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION + 'anchor = ["-p", "short"]\n')
    out = run_bin("eb-pipeline", ["check", "--site", str(env.site)])
    assert out.returncode == 2, out.stderr
    for key in ("scheduler.sbatch", "scheduler.squeue", "scheduler.scancel"):
        assert key in out.stderr, f"{key}: {out.stderr}"


def test_a_build_wrapper_wraps_a_line_built_in_a_grouped_allocation(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    wrap = write_exec(
        env.stubs / "wrap",
        '#!/bin/sh\necho "$*" >> "${STUB_DIR:?}/wrap.calls"\nshift\nexec "$@"\n',
    )
    sp = env.root / "shard-plan"
    sp.mkdir()
    (sp / "cpu-prerequisites.list").write_text(
        "Alpha-1.0-foss-2025a.eb\nBeta-1.0-foss-2025a.eb\n", encoding="utf-8"
    )
    (sp / "shard-01.list").write_text("App-1.0-foss-2025a.eb\n", encoding="utf-8")
    (sp / "plan.json").write_text(
        '{"cpu_prerequisites":{"file":"cpu-prerequisites.list",'
        '"waves":[{"index":0,"line_indices":[0,1]}]},'
        '"prelude":{"file":null},'
        '"shards":[{"name":"shard-01","file":"shard-01.list"}]}',
        encoding="utf-8",
    )
    text = env.site.read_text(encoding="utf-8")
    text += (
        f'\n[shards]\ncount = 2\neasyconfigs = ["{env.root}/ec"]\n'
        "lift_cpu_prerequisites = true\n\n"
        f'[build_wrappers]\n"Beta-1.0-foss-2025a.eb" = ["{wrap}", "--tag"]\n'
    )
    env.site.write_text(text, encoding="utf-8")
    listing = env.root / "list.txt"
    listing.write_text("App-1.0-foss-2025a.eb\n", encoding="utf-8")
    result_path = env.root / "result.json"
    out = run_bin(
        "eb-pipeline",
        [
            "run",
            "--site",
            str(env.site),
            "--list",
            str(listing),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "rwrap",
            "--log-stamp",
            "20260101_000005",
            "--shard-plan",
            str(sp),
            "--result",
            str(result_path),
        ],
        env={
            "STUB_DIR": str(env.root),
            "PATH": f"{env.stubs}:{os.environ.get('PATH', '')}",
        },
    )
    assert out.returncode == 0, out.stderr
    wrapped = env.calls("wrap.calls")
    assert len(wrapped) == 1, wrapped
    assert wrapped[0].startswith("--tag eb Beta-1.0-foss-2025a.eb"), wrapped
    body = json.loads(result_path.read_text(encoding="utf-8"))
    assert Path(body["log_dir"], "build-batch-cpu-prerequisites-0.stdout.log").is_file()
    assert len(body["lines"]) == 3
    assert all(line["status"] == "success" for line in body["lines"])


# =============================================================================
# Section 2: eb-pipeline run-batch direct CLI contracts
# =============================================================================


def test_run_batch_executes_waves_with_barrier_and_writes_report(
    tmp_path: Path,
) -> None:
    order_log = tmp_path / "order.log"
    worker = write_exec(
        tmp_path / "worker.sh",
        '#!/bin/sh\n'
        'stem="$1"\n'
        'echo "start $stem par=${EASYBUILD_PARALLEL:-unset} bp=${EASYBUILD_BUILDPATH:-unset}"\n'
        'echo "$stem" >> "$ORDER_LOG"\n'
        'exit 0\n',
    )
    bp_base = tmp_path / "bp"
    bp_base.mkdir()
    spec = {
        "concurrency": 2,
        "waves": [
            [
                {
                    "stem": "Alpha-1.0",
                    "argv": [str(worker), "Alpha-1.0"],
                    "env": {"ORDER_LOG": str(order_log)},
                    "log_path": str(tmp_path / "logs" / "Alpha-1.0.log"),
                },
                {
                    "stem": "Beta-1.0",
                    "argv": [str(worker), "Beta-1.0"],
                    "env": {"ORDER_LOG": str(order_log)},
                    "log_path": str(tmp_path / "logs" / "Beta-1.0.log"),
                },
            ],
            [
                {
                    "stem": "Gamma-1.0",
                    "argv": [str(worker), "Gamma-1.0"],
                    "env": {"ORDER_LOG": str(order_log)},
                    "log_path": str(tmp_path / "logs" / "Gamma-1.0.log"),
                },
            ],
        ],
    }
    spec_path = tmp_path / "spec.json"
    report_path = tmp_path / "report.json"
    spec_path.write_text(json.dumps(spec), encoding="utf-8")

    res = run_bin(
        "eb-pipeline",
        ["run-batch", "--spec", str(spec_path), "--report", str(report_path)],
        env={"EASYBUILD_PARALLEL": "8", "EASYBUILD_BUILDPATH": str(bp_base)},
    )
    assert res.returncode == 0, res.stderr
    order = order_log.read_text(encoding="utf-8").splitlines()
    assert len(order) == 3 and order[2] == "Gamma-1.0", order
    assert set(order[:2]) == {"Alpha-1.0", "Beta-1.0"}

    alpha_log = (tmp_path / "logs" / "Alpha-1.0.log").read_text(encoding="utf-8")
    beta_log = (tmp_path / "logs" / "Beta-1.0.log").read_text(encoding="utf-8")
    assert "par=4" in alpha_log and f"bp={bp_base}/Alpha-1.0" in alpha_log, alpha_log
    assert "par=4" in beta_log and f"bp={bp_base}/Beta-1.0" in beta_log, beta_log

    report = json.loads(report_path.read_text(encoding="utf-8"))
    assert [it["stem"] for it in report["items"]] == [
        "Alpha-1.0",
        "Beta-1.0",
        "Gamma-1.0",
    ]
    assert all(it["exit_code"] == 0 for it in report["items"])
    assert all(isinstance(it["duration_ms"], int) for it in report["items"])


def test_run_batch_preserves_item_failures_and_exits_with_first_nonzero(
    tmp_path: Path,
) -> None:
    worker = write_exec(
        tmp_path / "worker.sh",
        '#!/bin/sh\necho "ran $1"\nexit "$2"\n',
    )
    spec = {
        "concurrency": 1,
        "waves": [
            [
                {
                    "stem": "Ok-1.0",
                    "argv": [str(worker), "Ok-1.0", "0"],
                    "env": {},
                    "log_path": str(tmp_path / "Ok-1.0.log"),
                },
                {
                    "stem": "Fail-2.0",
                    "argv": [str(worker), "Fail-2.0", "7"],
                    "env": {},
                    "log_path": str(tmp_path / "Fail-2.0.log"),
                },
                {
                    "stem": "Peer-3.0",
                    "argv": [str(worker), "Peer-3.0", "0"],
                    "env": {},
                    "log_path": str(tmp_path / "Peer-3.0.log"),
                },
            ]
        ],
    }
    spec_path = tmp_path / "spec.json"
    report_path = tmp_path / "report.json"
    spec_path.write_text(json.dumps(spec), encoding="utf-8")

    res = run_bin(
        "eb-pipeline",
        ["run-batch", "--spec", str(spec_path), "--report", str(report_path)],
    )
    assert res.returncode == 7, res.stderr
    report = json.loads(report_path.read_text(encoding="utf-8"))
    by_stem = {it["stem"]: it["exit_code"] for it in report["items"]}
    assert by_stem == {"Ok-1.0": 0, "Fail-2.0": 7, "Peer-3.0": 0}


def test_run_batch_rejects_missing_flags_and_invalid_spec(tmp_path: Path) -> None:
    missing_report = run_bin("eb-pipeline", ["run-batch", "--spec", str(tmp_path / "s.json")])
    assert missing_report.returncode == 2
    assert "--report" in missing_report.stderr

    missing_spec = run_bin("eb-pipeline", ["run-batch", "--report", str(tmp_path / "r.json")])
    assert missing_spec.returncode == 2
    assert "--spec" in missing_spec.stderr

    extra_arg = run_bin(
        "eb-pipeline",
        [
            "run-batch",
            "--spec",
            str(tmp_path / "s.json"),
            "--report",
            str(tmp_path / "r.json"),
            "--bogus",
        ],
    )
    assert extra_arg.returncode == 2

    bad_spec = tmp_path / "bad.json"
    bad_spec.write_text("{not json\n", encoding="utf-8")
    res = run_bin(
        "eb-pipeline",
        ["run-batch", "--spec", str(bad_spec), "--report", str(tmp_path / "r.json")],
    )
    assert res.returncode == 1
    assert "invalid batch spec" in res.stderr


# =============================================================================
# Section 3: eb-pipeline run --resume-result (ports tests/resume_run.rs)
# =============================================================================

RESUME_EB_STACK = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in
  --version) echo "eb-stack 0.7.4"; exit 0;;
esac
[ "$1" = stack ] || exit 64
sub="$2"
shift 2
echo "$sub $*" >> "$D/eb-stack.calls"
case "$sub" in
  order)
    hashes=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --hashes-out) hashes="$2"; shift 2;;
        *) shift;;
      esac
    done
    [ -n "$hashes" ] || { echo "missing --hashes-out" >&2; exit 2; }
    mkdir -p "$(dirname "$hashes")"
    if [ -n "${STUB_ORDER_EMPTY:-}" ]; then
      : > "$hashes"
    else
      printf '%s\n' "${STUB_ORDER_HASHES:-deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef  Foo/1.0-foss-2025a}" > "$hashes"
    fi
    echo "hashes=$hashes modules=1 incomplete=${STUB_ORDER_INCOMPLETE:-0}"
    echo "order=$hashes builds=1"
    exit "${STUB_ORDER_EXIT:-0}";;
  shard)
    case "${STUB_SHARD:-ok}" in unsharded) exit 3;; fail) exit 1;; esac
    out=""; bl=""
    while [ $# -gt 0 ]; do
      [ "$1" = --out-dir ] && out="$2"
      [ "$1" = --build-list ] && bl="$2"
      shift
    done
    mkdir -p "$out"
    if [ "${STUB_SHARD:-ok}" = fromlist ]; then
      : > "$out/shard-01.list"
      : > "$out/shard-02.list"
      i=0
      while IFS= read -r l; do
        i=$((i + 1))
        echo "$l" >> "$out/shard-0$(( (i - 1) % 2 + 1 )).list"
      done < "$bl"
      echo '{"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
      exit 0
    fi
    exit 64;;
esac
exit 64
"""

RESUME_EB = r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/eb.calls"
case " $* " in
  *" --fetch "*) exit 0;;
esac
ec="$1"
stem=$(basename "$ec" .eb)
name=${stem%%-[0-9]*}
ver=${stem#"$name"-}
case ",${STUB_EB_FAIL:-}," in
  *",$stem,"*) echo "ERROR: $stem failed"; exit 1;;
esac
if [ -n "${EASYBUILD_INSTALLPATH:-}" ]; then
  dir="$EASYBUILD_INSTALLPATH/modules/all/$name"
  mkdir -p "$dir"
  printf 'help([[%s]])\n' "$stem" > "$dir/$ver.lua"
fi
exit 0
"""


@dataclass
class ResumeOut:
    code: int
    stdout: str
    stderr: str
    result: dict[str, Any] | None


@dataclass
class ResumeWorld:
    root: Path
    site: Path
    stubs: Path

    @classmethod
    def create(
        cls,
        root: Path,
        extra_fn: Callable[[Path], str] | None = None,
    ) -> ResumeWorld:
        root.mkdir(parents=True, exist_ok=True)
        extra = extra_fn(root) if extra_fn is not None else ""
        stubs = root / "stubs"
        stubs.mkdir(parents=True, exist_ok=True)
        write_exec(stubs / "eb-stack", RESUME_EB_STACK)
        write_exec(stubs / "eb", RESUME_EB)
        (root / "easyconfigs").mkdir(exist_ok=True)
        site = root / "site.toml"
        site.write_text(
            f"""
schema_version = 1
kind = "site"
[site]
name = "example"
[site.tools.eb_stack]
bin = "{stubs}/eb-stack"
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
{extra}
""",
            encoding="utf-8",
        )
        return cls(root=root, site=site, stubs=stubs)

    def invoke(
        self,
        cmd: str,
        list_text: str | None = None,
        vars_map: Mapping[str, str | None] | None = None,
        extra: Sequence[str] = (),
    ) -> ResumeOut:
        args: list[str] = [cmd, "--site", str(self.site)]
        if list_text is not None:
            list_path = self.root / "list.txt"
            list_path.write_text(list_text, encoding="utf-8")
            args.extend(
                ["--list", str(list_path), "--target", "cpu", "--build-type", "production"]
            )
        args.extend(extra)
        path_val = f"{self.stubs}:{os.environ.get('PATH', '')}"
        env_extra: dict[str, str | None] = {
            "PATH": path_val,
            "STUB_DIR": str(self.stubs),
        }
        if vars_map:
            env_extra.update(vars_map)
        proc = run_bin(
            "eb-pipeline",
            args,
            env=env_extra,
            strip_eessi=True,
            strip_pipeline_vars=True,
        )
        result: dict[str, Any] | None = None
        if cmd == "plan" and proc.returncode == 0:
            try:
                result = json.loads(proc.stdout)
            except json.JSONDecodeError:
                result = None
        else:
            for idx, arg in enumerate(extra):
                if arg == "--result" and idx + 1 < len(extra):
                    p = Path(extra[idx + 1])
                    if p.is_file():
                        try:
                            result = json.loads(p.read_text(encoding="utf-8"))
                        except json.JSONDecodeError:
                            result = None
                    break
        return ResumeOut(
            code=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
            result=result,
        )

    def calls(self, name: str) -> str:
        p = self.stubs / name
        return p.read_text(encoding="utf-8") if p.exists() else ""

    def clear_calls(self) -> None:
        for name in ("eb.calls", "eb-stack.calls"):
            (self.stubs / name).unlink(missing_ok=True)


def _resume_cfg(shards: int) -> Callable[[Path], str]:
    def _build(root: Path) -> str:
        return (
            f'\n[resume]\nenabled = true\neasyconfigs = ["{root}/easyconfigs"]\n'
            f"shards = {shards}\n"
        )

    return _build


def _resume_line(val: dict[str, Any], easyconfig: str) -> dict[str, Any]:
    for item in val["lines"]:
        if item.get("easyconfig") == easyconfig:
            return item
    raise AssertionError(f"no line {easyconfig!r} in {val}")


def test_dry_run_previews_a_resume(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    prior = w.root / "prior.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--run-id", "r1", "--log-stamp", "20260101_000001", "--result", str(prior)],
    )
    assert first.code == 0, first.stderr
    assert first.result is not None
    module = Path(_resume_line(first.result, "Foo-1.0-foss-2025a.eb")["outputs"][0])
    assert module.is_file(), module
    prior_bytes = prior.read_bytes()
    result = w.root / "preview.json"
    metrics = w.root / "metrics.txt"
    summary = w.root / "summary.txt"
    live_hashes = w.root / "logs" / "20260101_000001" / "cpu" / "input-hashes.txt"
    live_hash_bytes = live_hashes.read_bytes()
    w.clear_calls()
    preview = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--dry-run",
            "--resume-result",
            str(prior),
            "--result",
            str(result),
            "--metrics-file",
            str(metrics),
            "--summary",
            str(summary),
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000001",
        ],
    )
    assert preview.code == 0, preview.stderr
    assert preview.stdout == "[resume] all: skip\n", preview.stdout
    assert "dry run: resume preview" in preview.stderr
    assert w.calls("eb.calls") == ""
    order = w.calls("eb-stack.calls")
    assert "order " in order
    assert "20260101_000001-resume-preview/cpu/input-hashes.txt" in order
    assert prior.read_bytes() == prior_bytes
    assert live_hashes.read_bytes() == live_hash_bytes
    assert not result.exists()
    assert not metrics.exists()
    assert not summary.exists()
    assert (w.root / "logs" / "20260101_000001-resume-preview" / "cpu" / "input-hashes.txt").is_file()

    module.unlink()
    w.clear_calls()
    again = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--dry-run", "--resume-result", str(prior), "--run-id", "r1", "--log-stamp", "20260101_000001"],
    )
    assert again.code == 0, again.stderr
    assert again.stdout == "[resume] all: rebuild\n", again.stdout
    assert w.calls("eb.calls") == ""


def test_dry_run_resume_preview_refuses_a_changed_identity(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    prior = w.root / "prior.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--run-id", "r1", "--log-stamp", "20260101_000001", "--result", str(prior)],
    )
    assert first.code == 0, first.stderr
    recorded = json.loads(prior.read_text(encoding="utf-8"))
    recorded["input_digest"] = "0" * 64
    prior.write_text(json.dumps(recorded), encoding="utf-8")
    refused = w.root / "refused.json"
    w.clear_calls()
    preview = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--dry-run",
            "--resume-result",
            str(prior),
            "--result",
            str(refused),
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000001",
        ],
    )
    assert preview.code == 78, preview.stderr
    assert "input digest mismatch" in preview.stderr
    assert "[resume]" not in preview.stdout
    assert w.calls("eb.calls") == ""
    assert not refused.exists()


def test_dry_run_resume_preview_runs_a_configured_shard_planner(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(2))
    prior = w.root / "prior.json"
    first = w.invoke(
        "run",
        RUN_LIST,
        vars_map={"STUB_SHARD": "fromlist"},
        extra=["--run-id", "r1", "--log-stamp", "20260101_000021", "--result", str(prior)],
    )
    assert first.code == 0, first.stderr
    live_plan = w.root / "scratch" / "shards" / "r1" / "plan.json"
    assert live_plan.is_file(), live_plan
    live_plan_bytes = live_plan.read_bytes()
    w.clear_calls()
    preview = w.invoke(
        "run",
        RUN_LIST,
        vars_map={"STUB_SHARD": "fromlist"},
        extra=[
            "--dry-run",
            "--resume-result",
            str(prior),
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000021",
        ],
    )
    assert preview.code == 0, preview.stderr
    assert preview.stdout == "[resume] shard-01: skip\n[resume] shard-02: skip\n", preview.stdout
    assert w.calls("eb.calls") == ""
    calls = w.calls("eb-stack.calls")
    preview_shard = w.root / "scratch" / "shards" / ".resume-preview" / "r1-resume-preview"
    assert "order " in calls
    assert "shard " in calls
    assert str(preview_shard) in calls
    assert (preview_shard / "plan.json").is_file()
    assert live_plan.read_bytes() == live_plan_bytes


def test_dry_run_resume_preview_needs_resume_enabled(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path)
    prior = w.root / "prior.json"
    prior.write_text("{}\n", encoding="utf-8")
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--dry-run", "--resume-result", str(prior), "--run-id", "r1", "--log-stamp", STAMP],
    )
    assert out.code == 2, out.stderr
    assert "--resume-result needs [resume] enabled = true" in out.stderr
    assert w.calls("eb.calls") == ""


def test_dry_run_resume_preview_names_each_shard(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(2))
    prior = w.root / "prior.json"
    listed = "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\n"
    first = w.invoke(
        "run",
        listed,
        vars_map={"STUB_SHARD": "fromlist"},
        extra=["--run-id", "r1", "--log-stamp", "20260101_000001", "--result", str(prior)],
    )
    assert first.code == 0, first.stderr
    assert first.result is not None
    foo = Path(_resume_line(first.result, "Foo-1.0-foss-2025a.eb")["outputs"][0])
    bar = Path(_resume_line(first.result, "Bar-2.0-foss-2025a.eb")["outputs"][0])
    assert foo.is_file() and bar.is_file()
    live_shard = w.root / "scratch" / "shards" / "r1"
    live_plan = live_shard / "plan.json"
    assert live_plan.is_file()
    live_bytes = live_plan.read_bytes()
    marker = live_shard / "live-keep"
    marker.write_text("keep\n", encoding="utf-8")
    live_hashes = (w.root / "logs" / "20260101_000001" / "cpu" / "input-hashes.txt").read_bytes()
    bar.unlink()
    w.clear_calls()
    result = w.root / "preview.json"
    metrics = w.root / "metrics.txt"
    summary = w.root / "summary.txt"
    preview = w.invoke(
        "run",
        listed,
        vars_map={"STUB_SHARD": "fromlist"},
        extra=[
            "--dry-run",
            "--resume-result",
            str(prior),
            "--result",
            str(result),
            "--metrics-file",
            str(metrics),
            "--summary",
            str(summary),
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000001",
        ],
    )
    assert preview.code == 0, preview.stderr
    assert preview.stdout == "[resume] shard-01: skip\n[resume] shard-02: rebuild\n", preview.stdout
    assert w.calls("eb.calls") == ""
    stack = w.calls("eb-stack.calls")
    assert "order " in stack, stack
    assert "shard " in stack, stack
    assert f"{w.root}/scratch/shards/.resume-preview/r1-resume-preview" in stack, stack
    assert f"{w.root}/scratch/shards/r1 " not in stack, stack
    assert (w.root / "scratch" / "shards" / ".resume-preview" / "r1-resume-preview" / "plan.json").is_file()
    assert live_plan.read_bytes() == live_bytes
    assert marker.read_text(encoding="utf-8") == "keep\n"
    assert (w.root / "logs" / "20260101_000001" / "cpu" / "input-hashes.txt").read_bytes() == live_hashes
    assert (w.root / "logs" / "20260101_000001-resume-preview" / "cpu" / "input-hashes.txt").is_file()
    assert not result.exists()
    assert not metrics.exists()
    assert not summary.exists()


def test_dry_run_resume_preview_skips_admission_oom_and_source_fetch(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    prior = w.root / "prior.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--run-id", "r1", "--log-stamp", "20260101_000001", "--result", str(prior)],
    )
    assert first.code == 0, first.stderr
    assert first.result is not None
    module = Path(_resume_line(first.result, "Foo-1.0-foss-2025a.eb")["outputs"][0])
    assert module.is_file(), module
    module.unlink()
    root = w.root
    text = w.site.read_text(encoding="utf-8").replace(
        f'log_root = "{root}/logs"',
        f'log_root = "{root}/logs"\nsource_paths = ["{root}/src/cpu"]',
    )
    w.site.write_text(
        text
        + '\n[admission]\nquota_json = "/opt/q.json"\nreservations = "/scratch/res"\n'
        + "default_footprint = 500\n[sources]\n",
        encoding="utf-8",
    )
    w.clear_calls()
    preview = w.invoke(
        "run",
        SINGLE_LIST,
        vars_map={"SLURM_JOB_ID": None},
        extra=[
            "--dry-run",
            "--resume-result",
            str(prior),
            "--oom-preflight",
            "--node",
            "8:65536",
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000001",
        ],
    )
    assert preview.code == 0, preview.stderr
    assert preview.stdout == "[resume] all: rebuild\n", preview.stdout
    assert "admission:" not in preview.stderr
    assert w.calls("eb.calls") == ""
    stack = w.calls("eb-stack.calls")
    assert "order " in stack, stack
    assert "oom " not in stack, stack
    preview_log = root / "logs" / "20260101_000001-resume-preview" / "cpu"
    assert not (preview_log / "oom-preflight.yml").exists()
    assert not (preview_log / "oom-preflight.log").exists()


def test_dry_run_without_resume_keeps_its_output(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--dry-run", "--run-id", "r1", "--log-stamp", STAMP],
    )
    assert out.code == 0
    eb_stack = w.stubs / "eb-stack"
    expected = (
        "# [licences] not configured\n"
        f"[shard] {eb_stack} stack order --out {w.root}/logs/{STAMP}/cpu/input-order.txt "
        f"--hashes-out {w.root}/logs/{STAMP}/cpu/input-hashes.txt "
        f"--easyconfigs {w.root}/easyconfigs --root Foo==1.0\n"
        "# [sources] not configured\n"
        "# [admission] not configured\n"
        "[build] eb Foo-1.0-foss-2025a.eb\n"
        "# [checks] not configured\n"
        "# [caches] not configured\n"
        "# [logs] not configured\n"
    )
    assert out.stdout.encode("utf-8") == expected.encode("utf-8")
    assert out.stderr.encode("utf-8") == b"INFO [run] cpu: dry run: nothing executed\n"


def test_a_default_run_records_no_identity(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path)
    result_path = w.root / "result.json"
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            STAMP,
            "--result",
            str(result_path),
        ],
    )
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert "input_digest" not in out.result, out.result
    assert "outputs" not in _resume_line(out.result, "Foo-1.0-foss-2025a.eb")
    assert "order" not in w.calls("eb-stack.calls")

    plan = w.invoke("plan", SINGLE_LIST, extra=["--run-id", "plan"])
    assert plan.code == 0, plan.stderr
    assert plan.result is not None
    text = json.dumps(plan.result, separators=(",", ":"))
    assert "hashes-out" not in text, text
    assert "SLURM_RESTART_COUNT" not in text, text


def test_resume_records_a_digest_and_skips_a_unit_whose_module_remains(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    first_path = w.root / "first.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000001",
            "--result",
            str(first_path),
        ],
    )
    assert first.code == 0, first.stderr
    assert first.result is not None
    digest = first.result["input_digest"]
    assert isinstance(digest, str) and len(digest) == 64, digest
    assert all(c in "0123456789abcdefABCDEF" for c in digest), digest
    outputs = _resume_line(first.result, "Foo-1.0-foss-2025a.eb")["outputs"]
    assert len(outputs) == 1, outputs
    module = Path(outputs[0])
    assert module.is_file(), module
    stack = w.calls("eb-stack.calls")
    assert "order " in stack, stack
    assert "--hashes-out" in stack, stack
    assert "--easyconfigs" in stack, stack
    assert "--root Foo==1.0" in stack, stack
    assert "\nshard " not in stack and not stack.startswith("shard "), stack

    w.clear_calls()
    second_path = w.root / "second.json"
    second = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r2",
            "--log-stamp",
            "20260101_000002",
            "--resume-result",
            str(first_path),
            "--result",
            str(second_path),
        ],
    )
    assert second.code == 0, second.stderr
    assert "resumed" in second.stderr, second.stderr
    assert second.result is not None
    assert second.result["input_digest"] == digest
    assert second.result["counts"]["skipped"] == 1
    skipped = _resume_line(second.result, "Foo-1.0-foss-2025a.eb")
    assert skipped["status"] == "skipped"
    assert "outputs are still present" in skipped["note"]
    assert w.calls("eb.calls") == ""

    module.unlink()
    w.clear_calls()
    third_path = w.root / "third.json"
    third = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r3",
            "--log-stamp",
            "20260101_000003",
            "--resume-result",
            str(first_path),
            "--result",
            str(third_path),
        ],
    )
    assert third.code == 0, third.stderr
    assert third.result is not None
    assert _resume_line(third.result, "Foo-1.0-foss-2025a.eb")["status"] == "success"
    assert "Foo-1.0-foss-2025a.eb" in w.calls("eb.calls")


def test_result_may_atomically_replace_the_resume_result_after_it_is_read(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    shared = w.root / "result.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000004",
            "--result",
            str(shared),
        ],
    )
    assert first.code == 0, first.stderr
    first_inode = os.stat(shared).st_ino

    second = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r2",
            "--log-stamp",
            "20260101_000005",
            "--resume-result",
            str(shared),
            "--result",
            str(shared),
        ],
    )
    assert second.code == 0, second.stderr
    assert "resumed" in second.stderr, second.stderr
    assert second.result is not None
    assert second.result["run_id"] == "r2"
    assert second.result["counts"]["skipped"] == 1
    on_disk = json.loads(shared.read_text(encoding="utf-8"))
    assert on_disk == second.result
    assert os.stat(shared).st_ino != first_inode


def test_a_truncated_resume_result_is_rejected_without_replacing_it(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    shared = w.root / "result.json"
    truncated = b'{"kind":"result","input_digest":"abc","lines":['
    shared.write_bytes(truncated)

    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--resume-result", str(shared), "--result", str(shared)],
    )
    assert out.code == 2, out.stderr
    assert out.stdout == ""
    assert "EOF" in out.stderr, out.stderr
    assert shared.read_bytes() == truncated
    assert w.calls("eb.calls") == ""
    assert w.calls("eb-stack.calls") == ""


def test_a_changed_hash_file_refuses_the_resume(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    first_path = w.root / "first.json"
    first = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000011",
            "--result",
            str(first_path),
        ],
    )
    assert first.code == 0, first.stderr
    w.clear_calls()

    second_path = w.root / "second.json"
    second = w.invoke(
        "run",
        SINGLE_LIST,
        vars_map={"STUB_ORDER_HASHES": "ffff  Foo/1.0-foss-2025a"},
        extra=[
            "--run-id",
            "r2",
            "--log-stamp",
            "20260101_000012",
            "--resume-result",
            str(first_path),
            "--result",
            str(second_path),
        ],
    )
    assert second.code == 78, second.stderr
    assert "input digest mismatch" in second.stderr, second.stderr
    assert w.calls("eb.calls") == ""
    assert second.result is not None
    assert "input digest mismatch" in second.result["message"]
    assert second.result["lines"] == []


def test_a_failed_shard_is_rebuilt_and_a_successful_shard_is_skipped(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(2))
    first_path = w.root / "first.json"
    first = w.invoke(
        "run",
        RUN_LIST,
        vars_map={"STUB_SHARD": "fromlist", "STUB_EB_FAIL": "Bar-2.0-foss-2025a"},
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000021",
            "--result",
            str(first_path),
        ],
    )
    assert first.code == 1, first.stderr
    assert first.result is not None
    assert _resume_line(first.result, "Foo-1.0-foss-2025a.eb")["status"] == "success"
    assert _resume_line(first.result, "Foo-1.0-foss-2025a.eb")["unit"] == "shard-01"
    assert _resume_line(first.result, "Bar-2.0-foss-2025a.eb")["status"] == "failed"
    assert "shard " in w.calls("eb-stack.calls")

    w.clear_calls()
    second_path = w.root / "second.json"
    second = w.invoke(
        "run",
        RUN_LIST,
        vars_map={"STUB_SHARD": "fromlist"},
        extra=[
            "--run-id",
            "r2",
            "--log-stamp",
            "20260101_000022",
            "--resume-result",
            str(first_path),
            "--result",
            str(second_path),
        ],
    )
    assert second.code == 0, second.stderr
    assert second.result is not None
    assert _resume_line(second.result, "Foo-1.0-foss-2025a.eb")["status"] == "skipped"
    assert _resume_line(second.result, "Bar-2.0-foss-2025a.eb")["status"] == "success"
    eb_calls = w.calls("eb.calls")
    assert "Foo-1.0-foss-2025a.eb" not in eb_calls, eb_calls
    assert "Bar-2.0-foss-2025a.eb" in eb_calls, eb_calls


def test_resume_result_without_the_table_is_usage_and_writes_no_result(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path)
    prior = w.root / "prior.json"
    prior.write_text('{"kind":"result"}\n', encoding="utf-8")
    result_path = w.root / "result.json"
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=["--resume-result", str(prior), "--result", str(result_path)],
    )
    assert out.code == 2, out.stderr
    assert "[resume] enabled" in out.stderr, out.stderr
    assert not result_path.exists()


def test_a_prior_result_without_a_digest_is_refused_and_recorded(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    prior = w.root / "prior.json"
    prior.write_text(
        '{"schema_version":1,"kind":"result","lines":[]}\n', encoding="utf-8"
    )
    result_path = w.root / "result.json"
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000031",
            "--resume-result",
            str(prior),
            "--result",
            str(result_path),
        ],
    )
    assert out.code == 78, out.stderr
    assert "input_digest" in out.stderr, out.stderr
    assert out.result is not None
    assert "input_digest" in out.result["message"]
    assert w.calls("eb-stack.calls") == ""


def test_an_incomplete_order_is_refused(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, _resume_cfg(1))
    result_path = w.root / "result.json"
    out = w.invoke(
        "run",
        SINGLE_LIST,
        vars_map={"STUB_ORDER_INCOMPLETE": "2"},
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000041",
            "--result",
            str(result_path),
        ],
    )
    assert out.code == 78, out.stderr
    assert "incomplete" in out.stderr, out.stderr
    assert w.calls("eb.calls") == ""


def test_enabled_false_does_not_call_order(tmp_path: Path) -> None:
    w = ResumeWorld.create(tmp_path, lambda _r: "\n[resume]\nenabled = false\n")
    result_path = w.root / "result.json"
    out = w.invoke(
        "run",
        SINGLE_LIST,
        extra=[
            "--run-id",
            "r1",
            "--log-stamp",
            "20260101_000051",
            "--result",
            str(result_path),
        ],
    )
    assert out.code == 0, out.stderr
    assert out.result is not None
    assert "input_digest" not in out.result
    assert "order" not in w.calls("eb-stack.calls")


def test_resume_check_requires_absolute_trees_and_a_repository(
    tmp_path: Path,
) -> None:
    w = ResumeWorld.create(
        tmp_path,
        lambda _r: '\n[resume]\nenabled = true\neasyconfigs = ["relative"]\n',
    )
    out = w.invoke("check")
    assert out.code == 2, out.stderr
    assert "not an absolute path" in out.stderr, out.stderr

    r = str(w.root)
    slurm = f"""
schema_version = 1
kind = "site"
[site]
name = "example"
[scheduler]
kind = "slurm"
launch = "/opt/slurm/bin/srun"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{r}/scratch"
tmp = "{r}/tmp/{{job_dir}}"
build_path = "{r}/build/{{job_dir}}"
install_root = "{r}/install"
log_root = "{r}/logs"
job_dir = "{r}/local/{{user}}.{{job}}"
[modules]
init = []
[resume]
enabled = true
easyconfigs = ["{r}/easyconfigs"]
"""
    w.site.write_text(slurm, encoding="utf-8")
    out = w.invoke("check")
    assert out.code == 2, out.stderr
    assert "configs_repo" in out.stderr, out.stderr

    slurm_with_repo = slurm.replace(
        "log_root = ",
        f'configs_repo = "{r}/easyconfigs"\nlog_root = ',
    )
    w.site.write_text(slurm_with_repo, encoding="utf-8")
    out = w.invoke("check")
    assert out.code == 0, out.stderr

    plan = w.invoke("plan", SINGLE_LIST, extra=["--run-id", "plan"])
    assert plan.code == 0, plan.stderr
    assert plan.result is not None
    compact = json.dumps(plan.result, separators=(",", ":"))
    assert '"exec","job-dir","--resume","--"' in compact, compact
    assert _workspace_key(f"{r}/easyconfigs") in compact, compact


# =============================================================================
# Section 4: summary.json and summary.html (ports tests/summary.rs)
# =============================================================================

SUMMARY_WATCH = '[watch]\neasyconfigs = ["@ROOT@/robot"]\n'


def _build_real_artifacts(base_dir: Path) -> list[tuple[str, str]]:
    t = SiteFixture.create(base_dir, SUMMARY_WATCH)
    t.eessi_module("CMake", "3.27.6-GCCcore-13.2.0")
    (t.root / "robot").mkdir(parents=True, exist_ok=True)
    vars_map = eessi_vars(t, "2023.06")
    out = t.run("cpu", STAMP, SUMMARY_LIST, env=vars_map)
    assert out.returncode == 0, out.stderr

    result_text = (t.root / "result-cpu.json").read_text(encoding="utf-8")
    state_text = (
        t.root / "install" / ".eb-pipeline-watch" / "cpu.json"
    ).read_text(encoding="utf-8")

    plan_path = t.root / "plan.json"
    out = t.eb_pipeline(
        [
            "plan",
            "--site",
            str(t.site),
            "--list",
            str(t.root / "list-cpu.txt"),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--out",
            str(plan_path),
        ]
    )
    assert out.returncode == 0, out.stderr
    plan_text = plan_path.read_text(encoding="utf-8")

    out = t.eb_pipeline(["status", "--site", str(t.site), "--format", "json"])
    assert out.returncode == 0, out.stderr
    status_text = out.stdout

    watch_path = t.root / "watch-plan.json"
    out = t.eb_pipeline(
        [
            "watch",
            "--site",
            str(t.site),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            "20260102_000000",
            "--dry-run",
            "--plan-out",
            str(watch_path),
        ],
        env=vars_map,
    )
    assert out.returncode == 0, out.stderr
    watch_plan_text = watch_path.read_text(encoding="utf-8")

    artifacts = [
        ("result", result_text),
        ("plan", plan_text),
        ("status", status_text),
        ("watch-plan", watch_plan_text),
        ("watch-state", state_text),
    ]
    for kind, text in artifacts:
        parsed = json.loads(text)
        assert parsed["kind"] == kind, text
        assert "tool" not in parsed, f"{kind} has a summary's key: {text}"
    return artifacts


def _with_summary_file(root: Path, text: str) -> tuple[SiteFixture, Path]:
    t = SiteFixture.create(root, "")
    run_dir = t.run_dir(STAMP)
    run_dir.mkdir(parents=True, exist_ok=True)
    path = run_dir / "summary.json"
    path.write_text(text, encoding="utf-8")
    return t, path


def _status_of_runs(t: SiteFixture) -> str:
    out = t.eb_pipeline(["status", "--site", str(t.site)])
    assert out.returncode == 0, out.stderr
    return out.stdout


def _assert_refused_and_kept(root: Path, text: str, why: str) -> None:
    t, path = _with_summary_file(root, text)
    out = t.run("gpu", STAMP, SUMMARY_LIST)
    assert out.returncode == 1, out.stderr
    assert path.read_text(encoding="utf-8") == text
    error_lines = [
        line
        for line in out.stderr.splitlines()
        if line.startswith("ERROR [main] -: cannot write run summary: ")
    ]
    assert error_lines, f"no summary error in {out.stderr}"
    assert why in error_lines[0], error_lines[0]

    shown = _status_of_runs(t)
    assert shown.startswith(f"{STAMP}  ") and why in shown, shown


def test_a_run_writes_its_summary_as_json_and_html(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    out = t.run(
        "cpu",
        STAMP,
        SUMMARY_LIST,
        env={
            "STUB_EB_FAIL": "Bar-2.0-foss-2025a",
            "STUB_ROTATE_EXIT": "75",
        },
    )
    assert out.returncode == 1, out.stderr
    run_dir = t.run_dir(STAMP)
    assert (
        f"INFO [summary] cpu: summary.json and summary.html written in {run_dir}\n"
        in out.stderr
    ), out.stderr
    s = t.summary(STAMP)
    assert s["schema_version"] == 1
    assert s["kind"] == "summary"
    assert s["site"] == "t"
    assert s["run"] == STAMP
    assert s["exit_code"] == 1
    assert s["status"] == "failed"

    cpu = _named(s, "targets", "name", "cpu")
    assert cpu["command"] == "run"
    assert cpu["status"] == "failed"
    assert cpu["counts"]["success"] == 1
    assert cpu["counts"]["failed"] == 1
    assert isinstance(cpu["duration_seconds"], (int, float)), cpu

    foo = _named(cpu, "packages", "easyconfig", "Foo-1.0-foss-2025a.eb")
    assert foo["status"] == "success"
    assert foo["module"] == "Foo/1.0-foss-2025a"
    assert isinstance(foo["duration_seconds"], (int, float)), foo
    foo_log = run_dir / "cpu" / "Foo-1.0-foss-2025a.stdout.log"
    assert foo["log"] == str(foo_log)
    assert foo_log.is_file()

    bar = _named(cpu, "packages", "easyconfig", "Bar-2.0-foss-2025a.eb")
    assert bar["status"] == "failed"
    assert bar["exit_code"] == 1

    logs = _named(cpu, "phases", "name", "logs")
    assert logs["status"] == "skipped"
    assert logs["exit_code"] == 75
    assert ".eb-keep-logs-rotate.lock" in logs["reason"]
    assert _named(cpu, "phases", "name", "admission")["status"] == "not configured"

    html = (run_dir / "summary.html").read_text(encoding="utf-8")
    assert html.startswith("<!DOCTYPE html>"), html
    assert (
        '<h2 id="target-cpu">cpu: <span class="failed">failed</span></h2>' in html
    ), html
    assert '<a href="cpu/Foo-1.0-foss-2025a.stdout.log">' in html, html
    assert "eb-keep-logs rotate exited 75" in html, html
    assert '<td class="skipped">skipped</td>' in html, html
    for remote in ("<script", "http:", "https:", "src="):
        assert remote not in html, f"{remote} in {html}"


def test_targets_that_share_a_log_stamp_share_one_summary(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    assert t.run("cpu", STAMP, SUMMARY_LIST).returncode == 0
    out = t.run(
        "gpu",
        STAMP,
        SUMMARY_LIST,
        env={"STUB_EB_FAIL": "Foo-1.0-foss-2025a"},
    )
    assert out.returncode == 1, out.stderr
    s = t.summary(STAMP)
    assert [x["name"] for x in s["targets"]] == ["cpu", "gpu"]
    assert _named(s, "targets", "name", "cpu")["status"] == "success"
    assert s["exit_code"] == 1

    out = t.run("gpu", STAMP, SUMMARY_LIST)
    assert out.returncode == 0, out.stderr
    s = t.summary(STAMP)
    assert len(s["targets"]) == 2
    assert s["exit_code"] == 0
    assert s["status"] == "success"
    html = (t.run_dir(STAMP) / "summary.html").read_text(encoding="utf-8")
    assert 'id="target-gpu"' in html
    assert 'id="target-cpu"' in html


def test_a_corrupt_summary_is_not_replaced_by_one_target(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    assert t.run("cpu", STAMP, SUMMARY_LIST).returncode == 0
    assert t.run("gpu", STAMP, SUMMARY_LIST).returncode == 0
    path = t.run_dir(STAMP) / "summary.json"
    corrupt = b"{not json\n"
    path.write_bytes(corrupt)

    repeated = t.run("cpu", STAMP, SUMMARY_LIST)
    assert repeated.returncode == 1, repeated.stderr
    assert path.read_bytes() == corrupt
    assert "cannot write run summary: cannot parse" in repeated.stderr, repeated.stderr


def test_a_summary_with_another_kind_is_not_merged(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    assert t.run("cpu", STAMP, SUMMARY_LIST).returncode == 0
    path = t.run_dir(STAMP) / "summary.json"
    artifact = json.loads(path.read_text(encoding="utf-8"))
    artifact["kind"] = "result"
    foreign = json.dumps(artifact, indent=2) + "\n"
    path.write_text(foreign, encoding="utf-8")

    gpu = t.run("gpu", STAMP, SUMMARY_LIST)
    assert gpu.returncode == 1, gpu.stderr
    assert path.read_text(encoding="utf-8") == foreign
    assert "kind `result` is not `summary`" in gpu.stderr, gpu.stderr


def test_a_real_artifact_of_another_kind_is_named_by_run_and_status(
    tmp_path: Path,
) -> None:
    artifacts = _build_real_artifacts(tmp_path / "artifacts")
    for idx, (kind, text) in enumerate(artifacts):
        _assert_refused_and_kept(
            tmp_path / f"case_{idx}",
            text,
            f"kind `{kind}` is not `summary`",
        )


def test_another_kind_is_named_before_its_schema_version(tmp_path: Path) -> None:
    artifacts = _build_real_artifacts(tmp_path / "artifacts")
    for idx, (kind, text) in enumerate(artifacts):
        artifact = json.loads(text)
        artifact["schema_version"] = 2
        later = json.dumps(artifact, indent=2) + "\n"
        _assert_refused_and_kept(
            tmp_path / f"case_{idx}",
            later,
            f"kind `{kind}` is not `summary`",
        )


def test_a_summary_without_a_string_kind_is_refused(tmp_path: Path) -> None:
    t = SiteFixture.create(tmp_path / "seed", "")
    assert t.run("cpu", STAMP, SUMMARY_LIST).returncode == 0
    summary = t.summary(STAMP)

    missing = dict(summary)
    missing.pop("kind")
    _assert_refused_and_kept(
        tmp_path / "missing",
        json.dumps(missing, indent=2) + "\n",
        "missing string `kind`",
    )

    number = dict(summary)
    number["kind"] = 7
    _assert_refused_and_kept(
        tmp_path / "number",
        json.dumps(number, indent=2) + "\n",
        "missing string `kind`",
    )

    _assert_refused_and_kept(tmp_path / "array", "[]\n", "not a JSON object")


def test_a_summary_of_a_later_schema_is_replaced_by_run_and_refused_by_status(
    tmp_path: Path,
) -> None:
    later = '{"schema_version": 2, "kind": "summary", "entries": ["gone"]}'
    t, path = _with_summary_file(tmp_path / "site", later)
    shown = _status_of_runs(t)
    assert f"{path}: schema_version 2 is not 1" in shown, shown

    out = t.run("gpu", STAMP, SUMMARY_LIST)
    assert out.returncode == 0, out.stderr
    s = t.summary(STAMP)
    assert s["schema_version"] == 1
    assert s["kind"] == "summary"
    assert [x["name"] for x in s["targets"]] == ["gpu"]


def test_a_summary_without_an_integer_schema_version_is_kept(
    tmp_path: Path,
) -> None:
    for idx, version in enumerate(('"schema_version": "1",', "")):
        text = f'{{{version} "kind": "summary", "targets": []}}'
        _assert_refused_and_kept(
            tmp_path / f"v_{idx}", text, "missing integer `schema_version`"
        )


def test_a_dry_run_writes_no_summary(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    list_path = t.root / "list.txt"
    list_path.write_text(SUMMARY_LIST, encoding="utf-8")
    out = t.eb_pipeline(
        [
            "run",
            "--site",
            str(t.site),
            "--list",
            str(list_path),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--log-stamp",
            STAMP,
            "--dry-run",
        ]
    )
    assert out.returncode == 0, out.stderr
    assert not (t.run_dir(STAMP) / "summary.json").exists()

    out = t.run("cpu", STAMP, SUMMARY_LIST)
    assert out.returncode == 0, out.stderr
    assert (t.run_dir(STAMP) / "summary.json").is_file()


def test_a_summary_destination_directory_fails_the_run(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    (t.run_dir(STAMP) / "summary.json").mkdir(parents=True)
    out = t.run("cpu", STAMP, SUMMARY_LIST)
    assert out.returncode == 1, out.stderr
    assert "ERROR [main] -: cannot write run summary: " in out.stderr, out.stderr


def test_summary_record_refuses_a_symbolic_link_output_path(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    # 1) Symlink at summary.json pointing to an existing summary file
    t1 = site_factory("")
    assert t1.run("cpu", STAMP, SUMMARY_LIST).returncode == 0
    summary_path = t1.run_dir(STAMP) / "summary.json"
    outside_json = t1.root / "outside-summary.json"
    original = summary_path.read_text(encoding="utf-8")
    outside_json.write_text(original, encoding="utf-8")
    summary_path.unlink()
    os.symlink(outside_json, summary_path)

    out1 = t1.run("gpu", STAMP, SUMMARY_LIST)
    assert out1.returncode == 1, out1.stderr
    assert "ERROR [main] -: cannot write run summary: " in out1.stderr
    assert "output path is a symbolic link" in out1.stderr, out1.stderr
    assert summary_path.is_symlink()
    assert outside_json.read_text(encoding="utf-8") == original

    # 2) Dangling symlink at summary.html
    t2 = site_factory("")
    run_dir2 = t2.run_dir(STAMP)
    run_dir2.mkdir(parents=True)
    dangling_html = t2.root / "outside-summary.html"
    os.symlink(dangling_html, run_dir2 / "summary.html")

    out2 = t2.run("cpu", STAMP, SUMMARY_LIST)
    assert out2.returncode == 1, out2.stderr
    assert "output path is a symbolic link" in out2.stderr, out2.stderr
    assert (run_dir2 / "summary.html").is_symlink()
    assert not dangling_html.exists()

    # 3) Dangling symlink at summary.json
    t3 = site_factory("")
    run_dir3 = t3.run_dir(STAMP)
    run_dir3.mkdir(parents=True)
    dangling_json = t3.root / "outside-dangling.json"
    os.symlink(dangling_json, run_dir3 / "summary.json")

    out3 = t3.run("cpu", STAMP, SUMMARY_LIST)
    assert out3.returncode == 1, out3.stderr
    assert "ERROR [main] -: cannot write run summary: " in out3.stderr
    assert (run_dir3 / "summary.json").is_symlink()
    assert not dangling_json.exists()


def test_summary_record_refuses_a_fifo_summary_lock_promptly(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    run_dir = t.run_dir(STAMP)
    run_dir.mkdir(parents=True)
    lock = run_dir / ".summary.lock"
    os.mkfifo(lock, 0o600)

    out = t.run("cpu", STAMP, SUMMARY_LIST, timeout=10.0)
    assert out.returncode == 1, out.stderr
    assert f"{lock}: not a regular file" in out.stderr, out.stderr
    assert stat.S_ISFIFO(lock.lstat().st_mode)


def test_summary_record_refuses_a_fifo_summary_promptly(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    run_dir = t.run_dir(STAMP)
    run_dir.mkdir(parents=True)
    summary_path = run_dir / "summary.json"
    os.mkfifo(summary_path, 0o600)

    out = t.run("cpu", STAMP, SUMMARY_LIST, timeout=10.0)
    assert out.returncode == 1, out.stderr
    assert (
        f"cannot read {summary_path}: not a regular file" in out.stderr
    ), out.stderr


# =============================================================================
# Section 5: eb-pipeline status (ports tests/status.rs)
# =============================================================================

STATUS_A = "20260101_000000"
STATUS_B = "20260102_000000"
STATUS_C = "20260103_000000"


def _three_runs(site_factory: Callable[[str], SiteFixture]) -> SiteFixture:
    t = site_factory("")
    assert t.run("cpu", STATUS_A, SUMMARY_LIST).returncode == 0
    out_b_cpu = t.run(
        "cpu",
        STATUS_B,
        SUMMARY_LIST,
        env={"STUB_EB_FAIL": "Bar-2.0-foss-2025a"},
    )
    assert out_b_cpu.returncode == 1, out_b_cpu.stderr
    out_b_gpu = t.run(
        "gpu",
        STATUS_B,
        SUMMARY_LIST,
        env={"STUB_ROTATE_EXIT": "75"},
    )
    assert out_b_gpu.returncode == 0, out_b_gpu.stderr
    (t.run_dir(STATUS_C) / "cpu").mkdir(parents=True)
    (t.root / "logs" / "notes").mkdir(parents=True)
    return t


def _run_status(
    t: SiteFixture, extra: Sequence[str] = ()
) -> subprocess.CompletedProcess[str]:
    return t.eb_pipeline(["status", "--site", str(t.site), *extra])


def test_status_prints_the_last_runs_newest_first(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--last", "2"])
    assert out.returncode == 0, out.stderr
    lines = out.stdout.splitlines()
    assert len(lines) == 4, out.stdout
    assert (
        lines[0]
        == f"{STATUS_C}  no summary.json: the run is still going, or ended before writing one"
    )
    assert (
        lines[1]
        == f"{STATUS_B}  failed (exit 1)  {t.run_dir(STATUS_B) / 'summary.html'}"
    )
    assert lines[2].startswith("  cpu  run  failed   exit 1 "), out.stdout
    assert lines[2].endswith("  1 failed, 1 success; build failed"), out.stdout
    assert lines[3].startswith("  gpu  run  success  exit 0 "), out.stdout
    assert lines[3].endswith("  2 success; logs skipped (exit 75)"), out.stdout
    assert STATUS_A not in out.stdout


def test_default_status_output_stays_byte_for_byte_unchanged(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--last", "1"])
    expected = (
        f"{STATUS_C}  no summary.json: the run is still going, or ended before writing one\n"
    )
    assert out.returncode == 0
    assert out.stdout.encode("utf-8") == expected.encode("utf-8")
    assert out.stderr == ""


def test_problems_only_keeps_failed_and_incomplete_runs(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--problems-only", "--last", "3"])
    assert out.returncode == 0, out.stderr
    assert STATUS_C in out.stdout
    assert STATUS_B in out.stdout
    assert STATUS_A not in out.stdout


def test_problems_only_counts_matching_runs_for_last(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    failed = t.run(
        "cpu",
        STATUS_A,
        SUMMARY_LIST,
        env={"STUB_EB_FAIL": "Bar-2.0-foss-2025a"},
    )
    assert failed.returncode == 1, failed.stderr
    assert t.run("cpu", STATUS_B, SUMMARY_LIST).returncode == 0

    out = _run_status(t, ["--problems-only", "--last", "1", "--format", "json"])
    assert out.returncode == 0, out.stderr
    val = json.loads(out.stdout)
    assert len(val["runs"]) == 1
    assert val["runs"][0]["run"] == STATUS_A


def test_problems_only_evaluates_the_selected_target(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--target", "gpu", "--problems-only"])
    assert out.returncode == 0, out.stderr
    assert out.stdout == ""
    assert "no problematic runs under" in out.stderr, out.stderr


def test_status_as_json_carries_each_summary(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--format", "json"])
    assert out.returncode == 0, out.stderr
    val = json.loads(out.stdout)
    assert val["kind"] == "status"
    assert val["schema_version"] == 1
    runs = val["runs"]
    assert [r["run"] for r in runs] == [STATUS_C, STATUS_B, STATUS_A]
    assert runs[0]["error"].startswith("no summary.json")
    assert runs[1]["summary"]["exit_code"] == 1
    assert len(runs[1]["summary"]["targets"]) == 2
    assert runs[2]["summary"]["status"] == "success"


def test_status_of_one_target_shows_only_its_runs_and_entries(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--target", "gpu"])
    assert out.returncode == 0, out.stderr
    lines = out.stdout.splitlines()
    assert len(lines) == 2, out.stdout
    assert lines[0].startswith(f"{STATUS_B}  success (exit 0)  "), out.stdout
    assert lines[1].startswith("  gpu  run  success  exit 0 "), out.stdout


def test_status_does_not_report_another_target_as_the_selected_target(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    assert t.run("cpu", STATUS_A, SUMMARY_LIST).returncode == 0
    (t.run_dir(STATUS_A) / "gpu").mkdir()

    out = _run_status(t, ["--target", "gpu"])
    assert out.returncode == 0, out.stderr
    expected = (
        f"{STATUS_A}  {t.run_dir(STATUS_A) / 'summary.json'} has no target `gpu`\n"
    )
    assert out.stdout == expected
    assert out.stderr == ""


def test_the_columns_of_the_targets_line_up_across_runs(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    assert t.run("cpu", STATUS_A, SUMMARY_LIST).returncode == 0
    failed = t.run(
        "cpu",
        STATUS_B,
        SUMMARY_LIST,
        env={"STUB_EB_FAIL": "Bar-2.0-foss-2025a"},
    )
    assert failed.returncode == 1, failed.stderr
    out = _run_status(t)
    assert out.returncode == 0, out.stderr
    targets = [line for line in out.stdout.splitlines() if line.startswith("  ")]
    assert len(targets) == 2, out.stdout
    assert targets[0].startswith("  cpu  run  failed   exit 1 "), out.stdout
    assert targets[1].startswith("  cpu  run  success  exit 0 "), out.stdout


def test_status_without_runs_prints_nothing_and_says_so(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    out = _run_status(t)
    assert out.returncode == 0, out.stderr
    assert out.stdout == ""
    assert f"INFO [status] -: no runs under {t.root / 'logs'}" in out.stderr


def test_status_refuses_an_unknown_target_and_no_runs(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    out = _run_status(t, ["--target", "nope"])
    assert out.returncode == 2
    assert (
        "ERROR [main] -: unknown target `nope`; known: cpu, gpu" in out.stderr
    ), out.stderr

    out = _run_status(t, ["--last", "0"])
    assert out.returncode == 2
    assert "invalid value '0' for '--last <LAST>'" in out.stderr, out.stderr


def _package_lines(stdout: str) -> list[str]:
    return [line for line in stdout.splitlines() if line.startswith("    ")]


def _unfinished(summary: dict[str, Any]) -> list[dict[str, Any]]:
    found: list[dict[str, Any]] = []
    for target in summary["targets"]:
        for package in target["packages"]:
            if package["status"] != "success":
                found.append(package)
    return found


def test_status_help_names_lines() -> None:
    out = run_bin("eb-pipeline", ["status", "--help"])
    assert out.returncode == 0, out.stderr
    assert "--lines" in out.stdout
    assert "Under each target, list packages whose status is not success" in out.stdout


def test_status_without_lines_keeps_the_run_and_target_lines(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    plain = _run_status(t, ["--last", "2"])
    lined = _run_status(t, ["--lines", "--last", "2"])
    assert plain.returncode == 0, plain.stderr
    assert lined.returncode == 0, lined.stderr
    assert _package_lines(plain.stdout) == []
    kept = [line for line in lined.stdout.splitlines() if not line.startswith("    ")]
    assert kept == plain.stdout.splitlines()


def test_status_lines_count_matches_the_unfinished_packages(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    text = _run_status(t, ["--lines"])
    assert text.returncode == 0, text.stderr
    summary = json.loads((t.run_dir(STATUS_B) / "summary.json").read_text(encoding="utf-8"))
    unfinished = _unfinished(summary)
    package_lines = _package_lines(text.stdout)
    assert len(unfinished) == 1
    assert len(package_lines) == 1
    line = package_lines[0]
    package = unfinished[0]
    assert package["status"] != "success"
    assert line == f"    {package['easyconfig']}  {package['status']}  {package['log']}"
    assert "  success  " not in line
    for target in summary["targets"]:
        success = target["counts"].get("success", 0)
        total = sum(target["counts"].values())
        listed = [p for p in target["packages"] if p["status"] != "success"]
        assert len(listed) == total - success


def test_status_lines_json_uses_the_same_count(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    text = _run_status(t, ["--lines", "--last", "3"])
    doc = _run_status(t, ["--format", "json", "--lines", "--last", "3"])
    plain = _run_status(t, ["--format", "json", "--last", "3"])
    assert text.returncode == 0, text.stderr
    assert doc.returncode == 0, doc.stderr
    assert plain.returncode == 0, plain.stderr
    assert '"lines"' not in plain.stdout
    val = json.loads(doc.stdout)
    assert val["kind"] == "status"
    assert val["schema_version"] == 1
    json_count = 0
    for run in val["runs"]:
        if "error" in run:
            assert "lines" not in run
            assert "summary" not in run
            continue
        for target in run["summary"]["targets"]:
            listed = [p for p in target["packages"] if p["status"] != "success"]
            assert target["lines"] == listed
            success = target["counts"].get("success", 0)
            total = sum(target["counts"].values())
            assert len(target["lines"]) == total - success
            json_count += len(target["lines"])
    assert json_count == len(_package_lines(text.stdout))
    assert json_count == 1


def test_status_lines_keeps_an_unreadable_summary_line(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--lines", "--last", "1"])
    assert out.returncode == 0, out.stderr
    expected = (
        f"{STATUS_C}  no summary.json: the run is still going, or ended before writing one\n"
    )
    assert out.stdout == expected
    assert _package_lines(out.stdout) == []


def test_status_lines_combines_with_target_last_and_problems_only(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    cpu = _run_status(t, ["--lines", "--target", "cpu", "--problems-only", "--last", "2"])
    assert cpu.returncode == 0, cpu.stderr
    assert STATUS_C in cpu.stdout
    assert STATUS_B in cpu.stdout
    assert STATUS_A not in cpu.stdout
    assert len(_package_lines(cpu.stdout)) == 1
    gpu = _run_status(t, ["--lines", "--target", "gpu", "--problems-only"])
    assert gpu.returncode == 0, gpu.stderr
    assert gpu.stdout == ""
    assert "no problematic runs under" in gpu.stderr
    js = _run_status(
        t,
        ["--format", "json", "--lines", "--target", "cpu", "--problems-only", "--last", "1"],
    )
    assert js.returncode == 0, js.stderr
    val = json.loads(js.stdout)
    assert len(val["runs"]) == 1
    assert val["runs"][0]["run"] == STATUS_C
    assert "lines" not in val["runs"][0]
    assert val["runs"][0]["error"].startswith("no summary.json")


def test_status_lines_on_an_empty_log_root_stays_a_json_document(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory("")
    out = _run_status(t, ["--lines", "--format", "json"])
    assert out.returncode == 0, out.stderr
    doc = json.loads(out.stdout)
    assert doc["kind"] == "status"
    assert doc["runs"] == []
    assert f"no runs under {t.root / 'logs'}" in out.stderr


def test_status_json_lines_changes_only_the_target_lines(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    plain = json.loads(_run_status(t, ["--format", "json"]).stdout)
    out = _run_status(t, ["--format", "json", "--lines"])
    assert out.returncode == 0, out.stderr
    val = json.loads(out.stdout)
    assert [r["run"] for r in val["runs"]] == [STATUS_C, STATUS_B, STATUS_A]
    assert val["runs"][0] == plain["runs"][0]
    for run in val["runs"][1:]:
        assert list(run) == ["dir", "run", "summary"]
        for target in run["summary"]["targets"]:
            keys = list(target)
            assert keys.index("lines") + 1 == keys.index("list")
            assert target["lines"] == [pk for pk in target["packages"] if pk["status"] != "success"]
            del target["lines"]
    assert val == plain


def test_status_lines_keeps_the_target_line_above_its_packages(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = _three_runs(site_factory)
    out = _run_status(t, ["--last", "2", "--lines"])
    assert out.returncode == 0, out.stderr
    lines = out.stdout.splitlines()
    assert len(lines) == 5, out.stdout
    assert lines[0] == (
        f"{STATUS_C}  no summary.json: the run is still going, or ended before writing one"
    )
    assert lines[1] == f"{STATUS_B}  failed (exit 1)  {t.run_dir(STATUS_B) / 'summary.html'}"
    assert lines[2].startswith("  cpu  run  failed   exit 1 "), out.stdout
    bar = t.run_dir(STATUS_B) / "cpu" / "Bar-2.0-foss-2025a.stdout.log"
    assert lines[3] == f"    Bar-2.0-foss-2025a.eb  failed  {bar}", out.stdout
    assert lines[4].startswith("  gpu  run  success  exit 0 "), out.stdout
    assert "Foo-1.0-foss-2025a.eb" not in out.stdout


def test_status_rejects_a_value_on_lines(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    out = run_bin("eb-pipeline", ["status", "--lines=1"])
    assert out.returncode == 2, out.stderr
    assert "unexpected argument `--lines=1`" in out.stderr
    t = site_factory("")
    accepted = _run_status(t, ["--lines"])
    assert accepted.returncode == 0, accepted.stderr
    assert "unexpected argument" not in accepted.stderr
    assert accepted.stdout == ""


# =============================================================================
# Section 6: eb-pipeline metrics (ports tests/metrics.rs)
# =============================================================================

METRICS_RESULT = """{
  "kind": "result",
  "site": "small-lab",
  "target": "cpu",
  "build_type": "production",
  "run_id": "demo",
  "sharded": false,
  "exit_code": 1,
  "ended_at": "2026-11-17T20:00:00Z",
  "duration_seconds": 12.5,
  "counts": {"success": 2, "failed": 1},
  "phases": [{"name": "build", "status": "failed"}],
  "lines": [{"log": "/secret/path/Foo.log"}]
}
"""


def _metrics_with_schema_version(value: str) -> str:
    return METRICS_RESULT.replace("{", f'{{"schema_version": {value},', 1)


def _metrics_json_of(root: Path, text: str) -> subprocess.CompletedProcess[str]:
    root.mkdir(parents=True, exist_ok=True)
    path = root / "result.json"
    path.write_text(text, encoding="utf-8")
    return run_bin(
        "eb-pipeline",
        ["metrics", "--result", str(path), "--format", "json"],
    )


def test_metrics_prints_prometheus_for_a_failed_run(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(METRICS_RESULT, encoding="utf-8")
    out = run_bin("eb-pipeline", ["metrics", "--result", str(path)])
    assert out.returncode == 0, out.stderr
    text = out.stdout
    assert "eb_pipeline_exit_code{" in text, text
    assert "} 1\n" in text, text
    assert 'status="failed"} 1\n' in text, text
    assert 'status="success"} 2\n' in text, text
    assert 'status="pending"} 0\n' in text, text
    assert "eb_pipeline_last_run_timestamp_seconds{" in text, text
    assert "eb_pipeline_last_run_duration_seconds{" in text, text
    assert "eb_pipeline_items_built{" in text, text
    assert "eb_pipeline_items_failed{" in text, text
    assert "retried" not in text, text
    assert "/secret/path" not in text, text
    assert out.stderr == ""


def test_metrics_json_is_a_status_and_a_plan_is_refused(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(METRICS_RESULT, encoding="utf-8")
    out = run_bin(
        "eb-pipeline", ["metrics", "--result", str(path), "--format", "json"]
    )
    assert out.returncode == 0, out.stderr
    val = json.loads(out.stdout)
    assert val["kind"] == "status"
    assert val["ok"] is False
    assert val["counts"]["failed"] == 1
    assert "lines" not in val

    path.write_text('{"kind":"plan"}\n', encoding="utf-8")
    out = run_bin("eb-pipeline", ["metrics", "--result", str(path)])
    assert out.returncode == 2, out.stderr
    assert out.stdout == ""
    assert "kind `plan`" in out.stderr, out.stderr


def test_metrics_refuses_an_unknown_result_schema(tmp_path: Path) -> None:
    out = _metrics_json_of(tmp_path, _metrics_with_schema_version("99"))
    assert out.returncode == 2, out.stderr
    assert out.stdout == ""
    assert "result.schema_version must be 1" in out.stderr, out.stderr


def test_metrics_accepts_an_explicit_result_schema_version_1(tmp_path: Path) -> None:
    explicit = _metrics_json_of(tmp_path / "explicit", _metrics_with_schema_version("1"))
    assert explicit.returncode == 0, explicit.stderr
    omitted = _metrics_json_of(tmp_path / "omitted", METRICS_RESULT)
    assert omitted.returncode == 0, omitted.stderr
    assert explicit.stdout == omitted.stdout
    assert json.loads(explicit.stdout)["kind"] == "status"


def test_metrics_refuses_a_result_schema_version_that_is_not_the_integer_1(
    tmp_path: Path,
) -> None:
    for idx, value in enumerate(('"1"', "null", "1.0", "true", "[1]", "-1", "0")):
        out = _metrics_json_of(
            tmp_path / f"bad_{idx}", _metrics_with_schema_version(value)
        )
        assert out.returncode == 2, f"{value}: {out.stderr}"
        assert out.stdout == "", value
        assert "result.schema_version must be 1" in out.stderr, f"{value}: {out.stderr}"


# =============================================================================
# Section 7: [notify] webhook delivery and redaction (ports tests/notify.rs)
# =============================================================================

NOTIFY_SECRET = "s3cr3t-token"

NOTIFY_CURL_STUB = r"""#!/bin/sh
D="${STUB_DIR:?}"
n=$(( $(cat "$D/curl.count" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$n" > "$D/curl.count"
printf '%s\0' "$@" > "$D/curl.$n.args"
cat > "$D/curl.$n.stdin"
prev=
for a in "$@"; do
  if [ "$prev" = "--data-binary" ]; then
    case "$a" in
      @*) cp "${a#@}" "$D/curl.$n.body" ;;
    esac
  fi
  prev=$a
done
exit "${STUB_CURL_EXIT:-0}"
"""


def _install_curl(t: SiteFixture) -> None:
    write_exec(t.stubs / "curl", NOTIFY_CURL_STUB)


def _curl_count(t: SiteFixture) -> int:
    p = t.root / "curl.count"
    if not p.exists():
        return 0
    return int(p.read_text(encoding="utf-8").strip())


def _curl_args(t: SiteFixture, n: int) -> list[str]:
    p = t.root / f"curl.{n}.args"
    if not p.exists():
        return []
    return [part.decode("utf-8") for part in p.read_bytes().split(b"\x00") if part]


def _assert_no_secret(
    t: SiteFixture, out: subprocess.CompletedProcess[str]
) -> None:
    for text in (out.stderr, out.stdout):
        assert NOTIFY_SECRET not in text and "hunter2" not in text, text
    for path in (
        t.run_dir(STAMP) / "summary.json",
        t.run_dir(STAMP) / "summary.html",
        t.root / "result-cpu.json",
    ):
        if path.is_file():
            text = path.read_text(encoding="utf-8")
            assert NOTIFY_SECRET not in text, path


def test_a_run_posts_its_summary_to_the_webhook(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[notify]\nwebhook_env = "EB_TEST_WEBHOOK"\n')
    _install_curl(t)
    url = f"http://hook:hunter2@hooks.example/hook/{NOTIFY_SECRET}?key={NOTIFY_SECRET}"
    out = t.run("cpu", STAMP, SINGLE_LIST, env={"EB_TEST_WEBHOOK": url})
    assert out.returncode == 0, out.stderr
    assert _curl_count(t) == 1
    args = _curl_args(t, 1)
    assert any(a.lower() == "content-type: application/json" for a in args), args
    posted = json.loads((t.root / "curl.1.body").read_text(encoding="utf-8"))
    assert posted == t.summary(STAMP)
    assert posted["kind"] == "summary"
    assert posted["targets"][0]["name"] == "cpu"
    stdin_text = (t.root / "curl.1.stdin").read_text(encoding="utf-8")
    assert url in stdin_text, stdin_text
    assert (
        "INFO [notify] cpu: summary.json posted to http://hooks.example/...\n"
        in out.stderr
    ), out.stderr
    _assert_no_secret(t, out)


def test_a_webhook_that_fails_is_a_warning(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[notify]\nwebhook_env = "EB_TEST_WEBHOOK"\n')
    _install_curl(t)
    url = f"http://hooks.example/hook/{NOTIFY_SECRET}"
    out = t.run(
        "cpu",
        STAMP,
        SINGLE_LIST,
        env={"EB_TEST_WEBHOOK": url, "STUB_CURL_EXIT": "22"},
    )
    assert out.returncode == 0, out.stderr
    assert _curl_count(t) == 1
    assert (
        "WARN [notify] cpu: POST of summary.json to http://hooks.example/... failed: curl exited 22"
        in out.stderr
    ), out.stderr
    _assert_no_secret(t, out)


def test_an_unreachable_webhook_is_a_warning(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory(
        f'[notify]\nwebhook = "http://hooks.example/{NOTIFY_SECRET}"\n'
        "timeout_seconds = 5\n"
    )
    _install_curl(t)
    out = t.run(
        "cpu",
        STAMP,
        SINGLE_LIST,
        env={"STUB_EB_FAIL": "Foo-1.0-foss-2025a", "STUB_CURL_EXIT": "7"},
    )
    assert out.returncode == 1, out.stderr
    assert _curl_count(t) == 1
    assert (
        "WARN [notify] cpu: POST of summary.json to http://hooks.example/... failed: curl exited 7"
        in out.stderr
    ), out.stderr
    _assert_no_secret(t, out)


def test_when_problems_posts_only_after_a_run_that_did_not_exit_zero(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory(
        f'[notify]\nwebhook = "http://hooks.example/{NOTIFY_SECRET}"\nwhen = "problems"\n'
    )
    _install_curl(t)
    out = t.run("cpu", STAMP, SINGLE_LIST)
    assert out.returncode == 0, out.stderr
    assert _curl_count(t) == 0
    assert (
        "INFO [notify] cpu: the run exited 0 and notify.when is problems; nothing sent"
        in out.stderr
    ), out.stderr

    out = t.run(
        "gpu",
        STAMP,
        SINGLE_LIST,
        env={"STUB_EB_FAIL": "Foo-1.0-foss-2025a"},
    )
    assert out.returncode == 1, out.stderr
    assert _curl_count(t) == 1
    posted = json.loads((t.root / "curl.1.body").read_text(encoding="utf-8"))
    assert len(posted["targets"]) == 2
    assert posted["exit_code"] == 1
    _assert_no_secret(t, out)

    for subcmd in ("explain", "check"):
        checked = t.eb_pipeline([subcmd, "--site", str(t.site)])
        assert checked.returncode == 0, checked.stderr
        _assert_no_secret(t, checked)


def test_an_unset_webhook_variable_sends_nothing(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[notify]\nwebhook_env = "EB_TEST_WEBHOOK_UNSET"\n')
    out = t.run("cpu", STAMP, SINGLE_LIST, env={"EB_TEST_WEBHOOK_UNSET": None})
    assert out.returncode == 0, out.stderr
    assert (
        "WARN [notify] cpu: EB_TEST_WEBHOOK_UNSET is unset or empty; nothing sent"
        in out.stderr
    ), out.stderr


def test_notify_settings_are_checked_without_repeating_the_url(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    cases = (
        (
            f'webhook = "ftp://{NOTIFY_SECRET}.example.org/x"',
            "notify.webhook: must start with http:// or https://",
        ),
        (
            f'webhook = "https://:443/{NOTIFY_SECRET}"',
            "notify.webhook: names no host",
        ),
        (
            f'webhook = "https://h.example.org/{NOTIFY_SECRET}"\nwebhook_env = "X"',
            "notify: set webhook or webhook_env, not both",
        ),
        (
            'when = "weekly"',
            "notify: set webhook or webhook_env",
        ),
        (
            'webhook_env = "X"\nwhen = "weekly"',
            "notify.when: expected always or problems, found `weekly`",
        ),
        (
            'webhook_env = "1X"',
            "notify.webhook_env: `1X` is not a variable name",
        ),
    )
    for table, why in cases:
        t = site_factory(f"[notify]\n{table}\n")
        out = t.eb_pipeline(["check", "--site", str(t.site)])
        assert out.returncode == 2, f"{table}: {out.stderr}"
        assert why in out.stderr, f"{table}: {out.stderr}"
        assert NOTIFY_SECRET not in out.stderr, out.stderr


def test_an_unbracketed_ipv6_webhook_is_refused(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory(
        f'[notify]\nwebhook = "https://2001:db8::1:8443/{NOTIFY_SECRET}"\n'
    )
    out = t.eb_pipeline(["check", "--site", str(t.site)])
    assert out.returncode == 2, out.stderr
    assert (
        "notify.webhook: an IPv6 address must be enclosed in brackets" in out.stderr
    ), out.stderr
    _assert_no_secret(t, out)


# =============================================================================
# Section 8: [sbom] CycloneDX SBOM generation (ports tests/sbom.rs)
# =============================================================================

SBOM_EMPTY_STUB = r"""#!/bin/sh
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--out" ]; then out=$2; shift; fi
  shift
done
: > "$out"
"""

SBOM_TRUNCATED_STUB = r"""#!/bin/sh
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--out" ]; then out=$2; shift; fi
  shift
done
printf '{' > "$out"
"""


def test_a_clean_build_stores_the_cyclonedx_file_beside_the_summary(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    (t.root / "stack.lock.json").write_text("{}\n", encoding="utf-8")
    out = t.run("cpu", STAMP, SINGLE_LIST)
    assert out.returncode == 0, out.stderr
    doc = t.run_dir(STAMP) / "sbom.cdx.json"
    text = doc.read_text(encoding="utf-8")
    assert "CycloneDX" in text, text
    calls = t.calls("ebstack")
    assert "stack sbom" in calls, calls
    assert "--lock" in calls, calls
    assert str(doc) in calls, calls
    assert t.summary(STAMP)["exit_code"] == 0


def test_a_relative_lock_is_refused_before_any_build(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "stack.lock.json"\n')
    out = t.run("cpu", STAMP, SINGLE_LIST)
    assert out.returncode == 2, out.stderr
    assert "not an absolute path" in out.stderr, out.stderr
    assert "stack sbom" not in t.calls("ebstack")


def test_a_failed_build_does_not_ask_for_an_sbom(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    before = t.calls("ebstack")
    out = t.run(
        "cpu", STAMP, SINGLE_LIST, env={"STUB_EB_FAIL": "Foo-1.0-foss-2025a"}
    )
    assert out.returncode == 1, out.stderr
    assert t.calls("ebstack") == before
    assert not (t.run_dir(STAMP) / "sbom.cdx.json").exists()


def test_an_sbom_command_that_fails_fails_the_run_and_leaves_no_document(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    out = t.run("cpu", STAMP, SINGLE_LIST, env={"STUB_SBOM_FAIL": "1"})
    assert out.returncode == 1, out.stderr
    assert "stack sbom" in out.stderr, out.stderr
    assert not (t.run_dir(STAMP) / "sbom.cdx.json").exists()
    assert t.summary(STAMP)["exit_code"] == 1


def test_an_sbom_command_status_outside_the_contract_fails_the_run_with_1(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    for status in ("2", "3", "75", "78"):
        t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
        out = t.run("cpu", STAMP, SINGLE_LIST, env={"STUB_SBOM_FAIL": status})
        assert out.returncode == 1, f"sbom exit {status}: {out.stderr}"
        assert f"exited {status}" in out.stderr, f"sbom exit {status}: {out.stderr}"
        assert not (t.run_dir(STAMP) / "sbom.cdx.json").exists()
        assert t.summary(STAMP)["exit_code"] == 1, status


def test_a_success_without_a_new_document_does_not_accept_a_stale_one(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    doc = t.run_dir(STAMP) / "sbom.cdx.json"
    doc.parent.mkdir(parents=True, exist_ok=True)
    doc.write_text("stale\n", encoding="utf-8")
    out = t.run("cpu", STAMP, SINGLE_LIST, env={"STUB_SBOM_SKIP_WRITE": "1"})
    assert out.returncode == 1, out.stderr
    assert "wrote no" in out.stderr, out.stderr
    assert not doc.exists()
    assert t.summary(STAMP)["exit_code"] == 1


def test_a_success_with_an_empty_document_fails_the_run(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    for stub, phrase in (
        (SBOM_EMPTY_STUB, "wrote no non-empty"),
        (SBOM_TRUNCATED_STUB, "wrote invalid JSON"),
    ):
        t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
        write_exec(t.stubs / "eb-stack", stub)
        out = t.run("cpu", STAMP, SINGLE_LIST)
        doc = t.run_dir(STAMP) / "sbom.cdx.json"
        assert out.returncode == 1, f"{phrase}: {out.stderr}"
        assert phrase in out.stderr, f"{phrase}: {out.stderr}"
        assert not doc.exists(), phrase
        assert t.summary(STAMP)["exit_code"] == 1, phrase


def test_a_signalled_sbom_command_preserves_the_signal_exit_code(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    (t.root / "stack.lock.json").write_text("{}\n", encoding="utf-8")
    metrics = t.root / "pipeline.prom"
    out = t.run(
        "cpu",
        STAMP,
        SINGLE_LIST,
        extra=["--metrics-file", str(metrics)],
        env={"STUB_SBOM_SIGNAL": "TERM"},
    )
    assert out.returncode == 143, out.stderr
    assert "exited 143" in out.stderr, out.stderr
    result = json.loads((t.root / "result-cpu.json").read_text(encoding="utf-8"))
    assert result["exit_code"] == 143
    assert t.summary(STAMP)["exit_code"] == 143
    prom_text = metrics.read_text(encoding="utf-8")
    assert _sample_prom(prom_text, "eb_pipeline_exit_code") == 143.0, prom_text


def test_final_times_and_metrics_include_an_sbom_failure(
    site_factory: Callable[[str], SiteFixture],
) -> None:
    t = site_factory('[sbom]\nlock = "@ROOT@/stack.lock.json"\n')
    (t.root / "stack.lock.json").write_text("{}\n", encoding="utf-8")
    metrics = t.root / "pipeline.prom"
    out = t.run(
        "cpu",
        STAMP,
        SINGLE_LIST,
        extra=["--metrics-file", str(metrics)],
        env={"STUB_SBOM_DELAY": "0.2", "STUB_SBOM_FAIL": "1"},
    )
    assert out.returncode == 1, out.stderr
    result = json.loads((t.root / "result-cpu.json").read_text(encoding="utf-8"))
    assert result["exit_code"] == 1
    duration = float(result["duration_seconds"])
    assert duration >= 0.2, result
    started_sec = _parse_rfc3339_seconds(result["started_at"])
    ended_sec = _parse_rfc3339_seconds(result["ended_at"])
    wall_seconds = ended_sec - started_sec
    assert wall_seconds >= 0.2, result
    assert abs(wall_seconds - duration) < 0.1, result

    prom_text = metrics.read_text(encoding="utf-8")
    assert _sample_prom(prom_text, "eb_pipeline_exit_code") == 1.0, prom_text
    assert _sample_prom(prom_text, "eb_pipeline_last_run_result") == 0.0, prom_text
    assert (
        _sample_prom(prom_text, "eb_pipeline_last_run_duration_seconds") == duration
    ), prom_text
    assert (
        _sample_prom(prom_text, "eb_pipeline_last_run_timestamp_seconds") == ended_sec
    ), prom_text


# =============================================================================
# Section 9: Offline bundles (ports tests/offline_bundle.rs)
# =============================================================================

OFFLINE_EB_STACK = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-stack 0.8.1"; exit 0;; esac
echo "$*" >> "$D/eb-stack.calls"
case "$1 $2" in
  "stack order")
    shift 2; out=; easystack=; hashes=
    while [ $# -gt 0 ]; do
      case "$1" in
        --out) out="$2"; shift;;
        --easystack-out) easystack="$2"; shift;;
        --hashes-out) hashes="$2"; shift;;
      esac
      shift
    done
    if [ -n "$hashes" ]; then
      mkdir -p "$(dirname "$hashes")"
      printf '%s\n' 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef  Foo/1.0' > "$hashes"
      echo "hashes=$hashes modules=1 incomplete=0"
      echo "order=$hashes builds=1"
      exit 0
    fi
    printf '%s\n' 'Foo-1.0.eb' > "$out"
    printf '%s\n' 'easyconfigs:' '  - Foo-1.0.eb' > "$easystack";;
  "stack files")
    [ -f "$4" ] || exit 9;;
  "package inspect")
    shift 2; out=
    while [ $# -gt 0 ]; do
      [ "$1" = --out-dir ] && { out="$2"; shift; }
      shift
    done
    mkdir -p "$out"
    printf '%s\n' '{"kind":"package-plan"}' > "$out/package.plan.json"
    printf '%s\n' '{"bomFormat":"CycloneDX"}' > "$out/package.sbom.cdx.json";;
  *) exit 8;;
esac
"""

OFFLINE_EB = r"""#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/eb.calls"
case " $* " in
  *" --missing-modules "*)
    printf '%s\n' '1 out of 1 required modules missing:' '' '* Foo/1.0 (Foo-1.0.eb)';;
  *" --fetch "*)
    first="${EASYBUILD_SOURCEPATH%%:*}"
    mkdir -p "$first/extensions"
    printf source > "$first/Foo-1.0.tar.gz"
    printf patch > "$first/Foo-fix.patch"
    printf extension > "$first/extensions/helper.whl";;
  *)
    echo "$*" >> "$D/eb.build.calls"
    mkdir -p "$EASYBUILD_INSTALLPATH/modules/all/Foo"
    printf 'help([[Foo]])\n' > "$EASYBUILD_INSTALLPATH/modules/all/Foo/1.0.lua";;
esac
"""

OFFLINE_WRAPPER = r"""#!/bin/sh
echo "$*" >> "${STUB_DIR:?}/wrapper.calls"
exec "$@"
"""

OFFLINE_CURL = r"""#!/bin/sh
cat >/dev/null
"""


@dataclass
class OfflineFixture:
    root: Path
    site: Path
    list_path: Path
    bundle: Path

    @classmethod
    def create(
        cls, root: Path, *, wrapper: bool, asset_digest: str
    ) -> OfflineFixture:
        root.mkdir(parents=True, exist_ok=True)
        stubs = root / "stubs"
        sources = root / "sources"
        robot = root / "easyconfigs"
        stubs.mkdir(parents=True, exist_ok=True)
        robot.mkdir(parents=True, exist_ok=True)
        write_exec(stubs / "eb-stack", OFFLINE_EB_STACK)
        write_exec(stubs / "eb", OFFLINE_EB)
        write_exec(stubs / "offline", OFFLINE_WRAPPER)
        write_exec(stubs / "curl", OFFLINE_CURL)

        asset = root / "mnist.bin"
        asset.write_bytes(b"runtime data")
        foreign = root / "pyproject.toml"
        foreign.write_text("[project]\nname='demo'\nversion='1'\n", encoding="utf-8")

        wrapper_line = (
            f"offline_wrapper = [{json.dumps(str(stubs / 'offline'))}]\n"
            if wrapper
            else ""
        )
        site_text = (
            "schema_version = 1\n"
            'kind = "site"\n'
            "[site]\n"
            'name = "test"\n'
            "[site.tools.eb_stack]\n"
            f"bin = {json.dumps(str(stubs / 'eb-stack'))}\n"
            'min_version = "0.8"\n'
            "[scheduler]\n"
            'kind = "local"\n'
            "[[targets]]\n"
            'name = "cpu"\n'
            "[filesystems]\n"
            f"scratch = {json.dumps(str(root / 'scratch'))}\n"
            f"tmp = {json.dumps(str(root / 'tmp'))}\n"
            f"build_path = {json.dumps(str(root / 'build'))}\n"
            f"source_paths = [{json.dumps(str(sources))}]\n"
            f"install_root = {json.dumps(str(root / 'install'))}\n"
            f"log_root = {json.dumps(str(root / 'logs'))}\n"
            "[modules]\n"
            "init = []\n"
            "[sources]\n"
            f"easyconfigs = [{json.dumps(str(robot))}]\n"
            f"{wrapper_line}"
            "[[sources.assets]]\n"
            f"path = {json.dumps(str(asset))}\n"
            'url = "https://assets.invalid/mnist.bin"\n'
            f"sha256 = {json.dumps(asset_digest)}\n"
            'consumer = "image-test"\n'
            'local_name = "mnist.bin"\n'
            "[[sources.foreign]]\n"
            f"source = {json.dumps(str(foreign))}\n"
            'format = "pypi"\n'
            'toolchain = "foss/2026.1"\n'
            "[notify]\n"
            'when = "always"\n'
            'webhook = "https://notify.invalid/hook"\n'
            f"curl = {json.dumps(str(stubs / 'curl'))}\n"
        )
        site = root / "site.toml"
        site.write_text(site_text, encoding="utf-8")
        list_path = root / "build.list"
        list_path.write_text("Foo-1.0.eb\n", encoding="utf-8")
        return cls(
            root=root, site=site, list_path=list_path, bundle=root / "bundle"
        )

    def run(self, extra: Sequence[str] = ()) -> subprocess.CompletedProcess[str]:
        path_val = f"{self.root / 'stubs'}:{os.environ.get('PATH', '')}"
        return run_bin(
            "eb-pipeline",
            [
                "run",
                "--site",
                str(self.site),
                "--list",
                str(self.list_path),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--run-id",
                "offline-test",
                "--log-stamp",
                "20261117_220000",
                *extra,
            ],
            cwd=self.root,
            env={"PATH": path_val, "STUB_DIR": str(self.root)},
            strip_eessi=True,
            strip_pipeline_vars=True,
        )

    def plan(self) -> subprocess.CompletedProcess[str]:
        return run_bin(
            "eb-pipeline",
            [
                "plan",
                "--site",
                str(self.site),
                "--list",
                str(self.list_path),
                "--target",
                "cpu",
                "--build-type",
                "production",
                "--run-id",
                "offline-test",
                "--log-stamp",
                "20261117_220000",
                "--out",
                "-",
            ],
            cwd=self.root,
            strip_eessi=True,
            strip_pipeline_vars=True,
        )

    def calls(self, name: str) -> str:
        p = self.root / name
        return p.read_text(encoding="utf-8") if p.exists() else ""


def test_absent_and_disabled_offline_bundles_keep_default_plan_bytes_identical(
    tmp_path: Path,
) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    configured = f.site.read_text(encoding="utf-8")
    asset_start = configured.index("[[sources.assets]]")
    notify_start = configured.index("[notify]")
    absent_raw = configured[:asset_start] + configured[notify_start:]
    absent = (
        "\n".join(
            line
            for line in absent_raw.splitlines()
            if not line.startswith("easyconfigs = ")
            and not line.startswith("offline_wrapper = ")
        )
        + "\n"
    )

    f.site.write_text(absent, encoding="utf-8")
    without_offline = f.plan()
    assert without_offline.returncode == 0, without_offline.stderr

    f.site.write_text(configured, encoding="utf-8")
    disabled_offline = f.plan()
    assert disabled_offline.returncode == 0, disabled_offline.stderr
    assert disabled_offline.stdout == without_offline.stdout


def test_bundle_indexes_prefetched_and_runtime_assets_and_isolates_later_commands(
    tmp_path: Path,
) -> None:
    digest = _sha256_hex(b"runtime data")
    f = OfflineFixture.create(tmp_path, wrapper=True, asset_digest=digest)
    out = f.run(["--offline-bundle", str(f.bundle), "--require-offline"])
    assert out.returncode == 0, out.stderr

    planner = f.calls("eb-stack.calls")
    assert "stack order " in planner, planner
    assert "--root Foo==1.0" in planner, planner
    assert "stack files " in planner, planner
    assert "package inspect " in planner, planner
    assert (f.bundle / "planner" / "build-order.txt").is_file()
    assert (f.bundle / "planner" / "foreign-01" / "package.plan.json").is_file()

    manifest_text = (f.bundle / "manifest.json").read_text(encoding="utf-8")
    manifest = json.loads(manifest_text)
    assert manifest["kind"] == "offline-bundle"
    files = manifest["files"]
    assert sum(1 for e in files if e["consumer"] == "easybuild") == 3, manifest_text
    assert any(e["consumer"] == "eb-stack" for e in files), manifest_text
    runtime = next(e for e in files if e["consumer"] == "image-test")
    assert runtime["url"] == "https://assets.invalid/mnist.bin"
    assert runtime["sha256"] == digest
    for entry in files:
        assert (f.bundle / entry["object"]).is_file(), entry

    wrapped = f.calls("wrapper.calls")
    assert "eb Foo-1.0.eb" in wrapped, wrapped
    assert any("curl " in line and "--silent" in line for line in wrapped.splitlines()), wrapped
    assert "Foo-1.0.eb" in f.calls("eb.build.calls")

    again = f.run(["--offline-bundle", str(f.bundle), "--require-offline"])
    assert again.returncode == 2
    assert "must name an absent path" in again.stderr, again.stderr
    assert (f.bundle / "manifest.json").read_text(encoding="utf-8") == manifest_text


def test_a_bundle_manifest_is_not_taken_for_a_run_summary(tmp_path: Path) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    out = f.run(["--offline-bundle", str(f.bundle), "--require-offline"])
    assert out.returncode == 0, out.stderr

    manifest_text = (f.bundle / "manifest.json").read_text(encoding="utf-8")
    assert json.loads(manifest_text)["kind"] == "offline-bundle"
    summary_path = f.root / "logs" / "20261117_220000" / "summary.json"
    summary_path.write_text(manifest_text, encoding="utf-8")
    why = "kind `offline-bundle` is not `summary`"

    again = f.run()
    assert again.returncode == 1, again.stderr
    assert "cannot write run summary: " in again.stderr and why in again.stderr, (
        again.stderr
    )
    assert summary_path.read_text(encoding="utf-8") == manifest_text

    status = run_bin("eb-pipeline", ["status", "--site", str(f.site)])
    assert status.returncode == 0, status.stderr
    assert why in status.stdout, status.stdout


def test_default_run_does_not_plan_or_write_a_bundle(tmp_path: Path) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    out = f.run()
    assert out.returncode == 0, out.stderr
    assert f.calls("eb-stack.calls") == ""
    assert f.calls("wrapper.calls") == ""
    assert not f.bundle.exists()


def test_require_offline_needs_a_wrapper_and_asset_hashes_fail_closed(
    tmp_path: Path,
) -> None:
    f1 = OfflineFixture.create(
        tmp_path / "no_wrapper",
        wrapper=False,
        asset_digest=_sha256_hex(b"runtime data"),
    )
    out1 = f1.run(["--offline-bundle", str(f1.bundle), "--require-offline"])
    assert out1.returncode == 2
    assert f1.calls("eb-stack.calls") == ""
    assert f1.calls("eb.build.calls") == ""

    f2 = OfflineFixture.create(
        tmp_path / "bad_hash", wrapper=True, asset_digest="0" * 64
    )
    out2 = f2.run(["--offline-bundle", str(f2.bundle)])
    assert out2.returncode == 1
    assert "has SHA-256" in out2.stderr, out2.stderr
    assert f2.calls("eb.build.calls") == ""
    assert not (f2.bundle / "manifest.json").exists()


def test_a_prefetch_failure_refuses_to_build_or_publish_a_partial_bundle(
    tmp_path: Path,
) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    write_exec(
        f.root / "stubs" / "eb",
        '#!/bin/sh\ncase " $* " in *" --fetch "*) exit 7;; *) echo build >> "${STUB_DIR:?}/eb.build.calls";; esac\n',
    )
    out = f.run(["--offline-bundle", str(f.bundle), "--require-offline"])
    assert out.returncode == 1
    assert "no offline bundle was published" in out.stderr, out.stderr
    assert f.calls("eb.build.calls") == ""
    assert not (f.bundle / "manifest.json").exists()


def test_resumed_units_are_prefetched_again_when_writing_a_bundle(
    tmp_path: Path,
) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    site_text = f.site.read_text(encoding="utf-8")
    site_text += (
        f"\n[resume]\nenabled = true\n"
        f"easyconfigs = [{json.dumps(str(f.root / 'easyconfigs'))}]\n"
        "shards = 1\n"
    )
    f.site.write_text(site_text, encoding="utf-8")

    first = f.root / "first-result.json"
    out1 = f.run(["--result", str(first)])
    assert out1.returncode == 0, out1.stderr

    shutil.rmtree(f.root / "sources")
    (f.root / "sources").mkdir()
    for name in ("eb.calls", "eb.build.calls", "eb-stack.calls"):
        (f.root / name).unlink(missing_ok=True)

    second = f.root / "second-result.json"
    out2 = f.run(
        [
            "--resume-result",
            str(first),
            "--result",
            str(second),
            "--offline-bundle",
            str(f.bundle),
        ]
    )
    assert out2.returncode == 0, out2.stderr
    assert "--fetch" in f.calls("eb.calls")
    assert f.calls("eb.build.calls") == ""
    manifest = json.loads((f.bundle / "manifest.json").read_text(encoding="utf-8"))
    assert any(e["consumer"] == "easybuild" for e in manifest["files"]), manifest


def test_a_relative_bundle_below_a_source_root_does_not_index_itself(
    tmp_path: Path,
) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    text = f.site.read_text(encoding="utf-8").replace(
        f"{f.root}/sources", str(f.root)
    )
    f.site.write_text(text, encoding="utf-8")
    out = f.run(["--offline-bundle", "bundle"])
    assert out.returncode == 0, out.stderr
    manifest_text = (f.bundle / "manifest.json").read_text(encoding="utf-8")
    manifest = json.loads(manifest_text)
    assert all(
        e["consumer"] != "easybuild"
        or not str(e.get("url", "")).startswith("easybuild-source:bundle/")
        for e in manifest["files"]
    ), manifest_text


def test_configured_assets_must_be_regular_files(tmp_path: Path) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    asset = f.root / "mnist.bin"
    asset.unlink()
    os.symlink(f.root / "pyproject.toml", asset)
    out = f.run(["--offline-bundle", str(f.bundle)])
    assert out.returncode == 1
    assert "is not a regular file" in out.stderr, out.stderr
    assert not (f.bundle / "manifest.json").exists()


def test_foreign_inputs_are_inspected_when_selection_keeps_no_build_lines(
    tmp_path: Path,
) -> None:
    f = OfflineFixture.create(
        tmp_path, wrapper=True, asset_digest=_sha256_hex(b"runtime data")
    )
    text = f.site.read_text(encoding="utf-8").replace(
        'name = "cpu"\n[filesystems]',
        'name = "cpu"\n[targets.select]\noption = "--only"\nvalue = "cpu"\nwhen_absent = "none"\n[filesystems]',
    )
    f.site.write_text(text, encoding="utf-8")
    out = f.run(["--offline-bundle", str(f.bundle)])
    assert out.returncode == 0, out.stderr
    planner = f.calls("eb-stack.calls")
    assert "stack order" not in planner, planner
    assert "stack files" not in planner, planner
    assert "package inspect" in planner, planner
    assert (f.bundle / "manifest.json").is_file()


# =============================================================================
# Section 10: Output destination failure cleanup (ports tests/output_destinations.rs)
# =============================================================================

_FULL_FS_CHILD_SCRIPT = r"""
import os
import subprocess
import sys
import tempfile

eb_pipeline_bin = sys.argv[1]
with tempfile.TemporaryDirectory() as mp:
    mount = subprocess.run(
        ["mount", "-t", "tmpfs", "-o", "size=1m", "tmpfs", mp],
        capture_output=True,
        text=True,
    )
    if mount.returncode != 0:
        sys.exit(77)

    try:
        filler_path = os.path.join(mp, "filler")
        block = b"\x00" * 4096
        with open(filler_path, "wb", buffering=0) as fh:
            while True:
                try:
                    fh.write(block)
                except OSError:
                    break
            used = os.fstat(fh.fileno()).st_size
            assert used >= 8192, f"tmpfs filled before test was ready: used={used}"
            os.ftruncate(fh.fileno(), used - 4096)
            os.fsync(fh.fileno())

        output_path = os.path.join(mp, "site.toml")
        out = subprocess.run(
            [eb_pipeline_bin, "init", "--template", "eessi-site", "--out", output_path],
            capture_output=True,
            text=True,
        )
        assert out.returncode == 1, f"rc={out.returncode} stderr={out.stderr!r}"
        assert not os.path.exists(output_path), f"partial output remained at {output_path}"
    finally:
        subprocess.run(["umount", mp], check=False)
"""


def test_init_removes_a_partial_file_when_the_destination_fills() -> None:
    if shutil.which("unshare") is None:
        pytest.skip("unshare is unavailable")
    probe = subprocess.run(
        ["unshare", "-Ur", "-m", "true"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=10.0,
    )
    if probe.returncode != 0:
        pytest.skip("user and mount namespaces are unavailable")

    eb_bin = str(bin_path("eb-pipeline"))
    res = subprocess.run(
        [
            "unshare",
            "-Ur",
            "-m",
            sys.executable,
            "-c",
            _FULL_FS_CHILD_SCRIPT,
            eb_bin,
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=30.0,
    )
    if res.returncode == 77:
        pytest.skip("a private tmpfs cannot be mounted")
    assert res.returncode == 0, f"hostile-filesystem child failed: {res.stderr}"


# =============================================================================
# Section 11: Stdout and stderr write errors (ports tests/stdout_write_errors.rs)
# =============================================================================


@dataclass(frozen=True)
class _BinarySpec:
    name: str
    expected_exit: int
    report_args: Callable[[Path], list[str]]


def _report_pipeline(_root: Path) -> list[str]:
    return ["schema"]


def _report_cvmfs(_root: Path) -> list[str]:
    return ["--dry-run", "repo.example", "--", "true"]


def _report_junit(root: Path) -> list[str]:
    result = root / "junit-result.json"
    result.write_text(
        '{\n'
        '  "schema_version": 1,\n'
        '  "kind": "result",\n'
        '  "site": "example",\n'
        '  "target": "cpu",\n'
        '  "build_type": "production",\n'
        '  "run_id": "n",\n'
        '  "exit_code": 0,\n'
        '  "lines": []\n'
        '}\n',
        encoding="utf-8",
    )
    return ["--result", str(result)]


def _report_retry_list(root: Path) -> list[str]:
    list_path = root / "retry-list.txt"
    list_path.write_text("Foo-1.0.eb\n", encoding="utf-8")
    result = root / "retry-result.json"
    result.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "kind": "result",
                "site": "example",
                "target": "cpu",
                "build_type": "production",
                "run_id": "n",
                "list": str(list_path),
                "exit_code": 1,
                "lines": [
                    {
                        "easyconfig": "Foo-1.0.eb",
                        "status": "failed",
                        "log": "/tmp/fail.log",
                    }
                ],
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    return ["--result", str(result), "--list", str(list_path)]


def _report_shard_weights(root: Path) -> list[str]:
    result = root / "weights-result.json"
    result.write_text(
        '{\n'
        '  "schema_version": 1,\n'
        '  "kind": "result",\n'
        '  "site": "example",\n'
        '  "target": "cpu",\n'
        '  "build_type": "production",\n'
        '  "run_id": "n",\n'
        '  "ended_at": "2026-01-01T00:00:00Z",\n'
        '  "exit_code": 0,\n'
        '  "lines": [\n'
        '    {\n'
        '      "easyconfig": "Foo-1.0.eb",\n'
        '      "phase": "build",\n'
        '      "status": "success",\n'
        '      "duration_seconds": 1.0\n'
        '    }\n'
        '  ]\n'
        '}\n',
        encoding="utf-8",
    )
    return ["--result", str(result)]


def _report_test_map(root: Path) -> list[str]:
    list_path = root / "test-map-list.txt"
    list_path.write_text("Foo-1.0.eb\n", encoding="utf-8")
    return ["--list", str(list_path), "--format", "eessi-modules"]


_BINARY_SPECS: tuple[_BinarySpec, ...] = (
    _BinarySpec("eb-pipeline", 1, _report_pipeline),
    _BinarySpec("eb-cvmfs", 2, _report_cvmfs),
    _BinarySpec("eb-junit", 2, _report_junit),
    _BinarySpec("eb-retry-list", 2, _report_retry_list),
    _BinarySpec("eb-shard-weights", 2, _report_shard_weights),
    _BinarySpec("eb-test-map", 2, _report_test_map),
)


def _cmd_for_spec(spec: _BinarySpec, kind: str, root: Path) -> list[str]:
    binary = str(bin_path(spec.name))
    if kind == "report":
        return [binary, *spec.report_args(root)]
    if kind == "help":
        return [binary, "--help"]
    if kind == "version":
        return [binary, "--version"]
    raise AssertionError(f"unknown output kind: {kind}")


def _canonical_stdout_error(stderr: str) -> str | None:
    marker = "cannot write stdout:"
    found: str | None = None
    for line in stderr.splitlines():
        idx = line.find(marker)
        if idx != -1:
            found = line[idx:]
    return found


def _exit_with_unwritable_stderr(
    cmd: list[str], *, stdout_full: bool, fault: str
) -> int:
    env = clean_env(strip_eessi=True, strip_pipeline_vars=True)
    stdout_fh = open("/dev/full", "wb") if stdout_full else None
    stderr_fh = open("/dev/full", "wb") if fault == "full" else None
    stderr_fd = closed_stdout_fd() if fault == "closed_pipe" else -1
    try:
        proc = subprocess.run(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=stdout_fh if stdout_fh is not None else subprocess.DEVNULL,
            stderr=stderr_fh if stderr_fh is not None else stderr_fd,
            timeout=30.0,
        )
        return proc.returncode
    finally:
        if stdout_fh is not None:
            stdout_fh.close()
        if stderr_fh is not None:
            stderr_fh.close()
        if stderr_fd >= 0:
            os.close(stderr_fd)


def test_every_binary_names_stdout_and_fails_when_stdout_write_fails(
    tmp_path: Path,
) -> None:
    if not Path("/dev/full").exists():
        pytest.skip("/dev/full is unavailable")
    env = clean_env(strip_eessi=True, strip_pipeline_vars=True)
    failures: list[str] = []
    expected_message: str | None = None
    for spec in _BINARY_SPECS:
        for kind in ("report", "help", "version"):
            cmd = _cmd_for_spec(spec, kind, tmp_path)
            with open("/dev/full", "wb") as full:
                res = subprocess.run(
                    cmd,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=full,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=30.0,
                )
            if res.returncode != spec.expected_exit:
                failures.append(
                    f"{spec.name} {kind} exited with {res.returncode}, "
                    f"expected {spec.expected_exit}: {res.stderr}"
                )
                continue
            observed = _canonical_stdout_error(res.stderr)
            if observed is None:
                failures.append(
                    f"{spec.name} {kind} did not report a canonical stdout "
                    f"write error: {res.stderr}"
                )
                continue
            if expected_message is None:
                expected_message = observed
            elif observed != expected_message:
                failures.append(
                    f"{spec.name} {kind} used a different stdout error message: "
                    f"{observed}; expected {expected_message}"
                )
    assert not failures, "stdout write contract mismatches:\n" + "\n".join(failures)


def test_every_binary_keeps_its_exit_code_when_stdout_and_stderr_are_unwritable(
    tmp_path: Path,
) -> None:
    if not Path("/dev/full").exists():
        pytest.skip("/dev/full is unavailable")
    failures: list[str] = []
    for spec in _BINARY_SPECS:
        for kind in ("report", "help", "version"):
            for fault in ("full", "closed_pipe"):
                code = _exit_with_unwritable_stderr(
                    _cmd_for_spec(spec, kind, tmp_path),
                    stdout_full=True,
                    fault=fault,
                )
                if code != spec.expected_exit:
                    failures.append(
                        f"{spec.name} {kind} with stdout and stderr {fault} "
                        f"exited with {code}, expected {spec.expected_exit}"
                    )
    assert not failures, (
        "an unwritable stderr changed an exit code:\n" + "\n".join(failures)
    )


def test_every_binary_keeps_its_usage_exit_code_when_stderr_is_unwritable() -> None:
    if not Path("/dev/full").exists():
        pytest.skip("/dev/full is unavailable")
    failures: list[str] = []
    for spec in _BINARY_SPECS:
        for fault in ("full", "closed_pipe"):
            code = _exit_with_unwritable_stderr(
                [str(bin_path(spec.name)), "--no-such-option"],
                stdout_full=False,
                fault=fault,
            )
            if code != 2:
                failures.append(
                    f"{spec.name} with stderr {fault} exited with {code}, expected 2"
                )
    assert not failures, (
        "an unwritable stderr changed a usage exit code:\n" + "\n".join(failures)
    )


# =============================================================================
# Section 12: Advisory LockHolder semantics (ports tests/lock_holder.rs)
# =============================================================================


def _try_flock(path: Path, flags: int) -> bool:
    with open(path, "rb") as fh:
        try:
            fcntl.flock(fh.fileno(), flags | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
        return True


def _is_lock_free(path: Path) -> bool:
    return _try_flock(path, fcntl.LOCK_EX)


def _try_lock_shared(path: Path) -> bool:
    return _try_flock(path, fcntl.LOCK_SH)


def test_an_in_process_descriptor_copied_by_a_fork_keeps_the_lock_after_release(
    tmp_path: Path,
) -> None:
    path = tmp_path / "lock"
    held = open(path, "w+b")
    try:
        fcntl.flock(held.fileno(), fcntl.LOCK_EX)
        proc = subprocess.Popen(
            ["sh", "-c", "echo ready; exec cat >/dev/null"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            pass_fds=(held.fileno(),),
            text=True,
        )
        try:
            assert proc.stdout is not None
            assert proc.stdout.readline() == "ready\n"
            held.close()
            assert not _is_lock_free(path)
            assert proc.stdin is not None
            proc.stdin.close()
            assert proc.wait(timeout=5.0) == 0
            assert _is_lock_free(path)
        finally:
            _kill_and_reap(proc)
    finally:
        held.close()


def test_a_released_lock_is_free_although_a_fork_ran_while_it_was_held(
    tmp_path: Path,
) -> None:
    path = tmp_path / "lock"
    holder = LockHolder(path, shared=False)
    proc = subprocess.Popen(
        ["sh", "-c", "echo ready; exec cat >/dev/null"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        close_fds=False,
        text=True,
    )
    try:
        assert proc.stdout is not None
        assert proc.stdout.readline() == "ready\n"
        holder.release()
        assert _is_lock_free(path)
        assert proc.stdin is not None
        proc.stdin.close()
        assert proc.wait(timeout=5.0) == 0
    finally:
        holder.release()
        _kill_and_reap(proc)


def test_a_shared_lock_keeps_an_exclusive_one_out_until_it_is_released(
    tmp_path: Path,
) -> None:
    path = tmp_path / "lock"
    holder = LockHolder(path, shared=True)
    try:
        assert _try_lock_shared(path)
        assert not _is_lock_free(path)
    finally:
        holder.release()
    assert _is_lock_free(path)


def test_an_exclusive_lock_keeps_a_shared_one_out_until_it_is_dropped(
    tmp_path: Path,
) -> None:
    path = tmp_path / "lock"
    with LockHolder(path, shared=False):
        assert not _try_lock_shared(path)
    assert _try_lock_shared(path)


def test_slurm_launch_reports_worker_separately_from_anchor(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, RUN_ADMISSION + 'anchor = ["-p", "short"]\n')
    _anchor_stubs(env, "RUNNING")
    launcher = write_exec(
        env.stubs / "srun",
        r"""#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --*=*) shift ;;
    -*) shift; [ $# -gt 0 ] && shift ;;
    *) break ;;
  esac
done
echo "srun: job 104 queued and waiting for resources" >&2
echo "private launcher diagnostic, only in phase log" >&2
export SLURM_JOB_ID=104 SLURM_STEP_ID=0 SLURM_PROCID=0
exec "$@"
""",
    )
    env.site.write_text(
        env.site.read_text(encoding="utf-8").replace(
            'kind = "local"', f'kind = "slurm"\nlaunch = "{launcher}"'
        ),
        encoding="utf-8",
    )
    dry = env.go(RUN_LIST, extra=["--dry-run"])
    assert dry.code == 0, dry.stderr
    assert "__worker-status" not in dry.stdout.decode()
    eb = env.stubs / "eb"
    body = eb.read_text(encoding="utf-8")
    write_exec(
        eb,
        body.replace(
            "\n",
            '\ncase "$1" in Foo-*) while [ ! -f "$STUB_DIR/release" ]; do sleep 0.05; done ;; esac\n',
            1,
        ),
    )
    proc = env.driver(RUN_LIST)
    assert proc.stderr is not None
    early = b""
    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if select.select([proc.stderr], [], [], 0.1)[0]:
                buf = os.read(proc.stderr.fileno(), 4096)
                if not buf:
                    break
                early += buf
            if b"build:Foo-1.0-foss-2025a: started in Slurm job 104, step 0" in early:
                break
        assert b"build:Foo-1.0-foss-2025a: started in Slurm job 104, step 0" in early, early
        assert proc.poll() is None, early
    finally:
        (env.root / "release").touch()
        out = env.finish(proc)
    assert out.code == 0, out.stderr
    console = early.decode("utf-8", errors="replace") + out.stderr
    assert "anchor job 77 holds" in console
    assert "reservation holder, not a build worker" in console
    assert "launching; combined stdout/stderr:" in console
    assert "Slurm job 104 queued for resources" in console
    assert "started in Slurm job 104, step 0" in console
    assert "started in Slurm job 77" not in console
    assert "private launcher diagnostic" not in console
    assert out.result is not None
    for line in out.result["lines"]:
        log = Path(line["log"])
        assert f"launching; combined stdout/stderr: {log}" in console
        assert "private launcher diagnostic" in log.read_text(encoding="utf-8")


def test_local_run_prints_no_slurm_worker_status(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    out = env.go(RUN_LIST)
    assert out.code == 0, out.stderr
    assert "launching; combined stdout/stderr" not in out.stderr
    assert "[worker]" not in out.stderr
    assert "not a build worker" not in out.stderr

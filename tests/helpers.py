"""Shared black-box CLI test harness for the Zig eb-pipeline binaries.

Mirrors the stub scripts, fixture layout, advisory locks, and process
helpers used by the Rust parity oracle so the entire CLI contract stays
covered with zero Rust toolchain dependency.
"""

from __future__ import annotations

import fcntl
import json
import os
import signal
import struct
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Mapping, Sequence

REPO_ROOT = Path(__file__).resolve().parent.parent
STAMP = "20260101_000000"

EB_STUB = r"""#!/bin/sh
D="${STUB_DIR:?}"
ec="$1"; stem="${ec##*/}"; stem="${stem%.eb}"
echo "$*" >> "$D/eb.calls"
case ",${STUB_EB_FAIL:-}," in *",$stem,"*) echo "ERROR: $stem failed"; exit 1;; esac
[ -n "${STUB_EB_INSTALL:-}" ] || exit 0
name="${stem%%-*}"; ver="${stem#*-}"
root="$EASYBUILD_INSTALLPATH/software/$name/$ver"
mod="$EASYBUILD_INSTALLPATH/modules/all/$name/$ver.lua"
case " $* " in
  *" --rebuild "*) rm -rf "$root";;
  *) if [ -f "$mod" ]; then echo "$stem is already installed"; exit 0; fi;;
esac
mkdir -p "$root/easybuild" "${mod%/*}"
echo "name = '$name'" > "$root/easybuild/$stem.eb"
: > "$root/easybuild/easybuild-$name-$ver-$(date +%s%N).log"
printf 'help([==[%s]==])\nlocal root = "%s"\n' "$name" "$root" > "$mod"
exit 0
"""

EB_STACK_STUB = r"""#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-stack 0.10.0"; exit 0;; esac
echo "$*" >> "$D/ebstack.calls"
cmd="$1"; shift
if [ "$cmd" = stack ]; then cmd="stack-$1"; shift; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) out="$2"; shift;;
    --out) outfile="$2"; shift;;
    --lock) lock="$2"; shift;;
    --changed) changed="$2"; shift;;
    --build-list) list="$2"; shift;;
  esac
  shift
done
[ -n "${STUB_EB_STACK_FAIL:-}" ] && { echo "error: stub failure"; exit "$STUB_EB_STACK_FAIL"; }
[ "$cmd" = stack-sbom ] && [ -n "${STUB_SBOM_DELAY:-}" ] && sleep "$STUB_SBOM_DELAY"
[ "$cmd" = stack-sbom ] && [ -n "${STUB_SBOM_SIGNAL:-}" ] && kill "-$STUB_SBOM_SIGNAL" "$$"
[ "$cmd" = stack-sbom ] && [ -n "${STUB_SBOM_FAIL:-}" ] && { echo "error: sbom"; exit "$STUB_SBOM_FAIL"; }
[ "$cmd" = stack-sbom ] && [ -n "${STUB_SBOM_SKIP_WRITE:-}" ] && exit 0
[ -n "${out:-}" ] && mkdir -p "$out"
touch "$D/deps.tsv" "$D/order.txt" "$D/missing.txt"
case "$cmd" in
  rebuild-set)
    rows=$(awk -F'\t' 'NR == FNR { c[$1] = 1; next }
      ($2 in c) { printf "%s{\"changed\":\"%s\",\"dependent\":\"%s\",\"class\":\"%s\",\"edge_kind\":\"%s\",\"reason\":\"stub\"}", (n++ ? "," : ""), $2, $1, $3, $4 }' "$changed" "$D/deps.tsv")
    if [ -n "${STUB_REBUILD_SET_JSON+x}" ]; then
      printf '%s' "$STUB_REBUILD_SET_JSON" > "$out/rebuild-set.json"
    else
      printf '{"schema_version":5,"rows":[%s]}\n' "$rows" > "$out/rebuild-set.json"
    fi;;
  stack-sbom)
    printf '%s\n' '{"bomFormat":"CycloneDX","specVersion":"1.5"}' > "$outfile";;
  stack-shard)
    awk 'NR == FNR { o[$1] = NR; next } { print (($1 in o) ? o[$1] : 100000 + FNR) "\t" $0 }' "$D/order.txt" "$list" \
      | sort -n | cut -f2- > "$out/shard-01.list"
    lines=$(awk 'FILENAME == ARGV[1] { need[$1] = need[$1] "\"" $2 "\","; next }
      { m = $1; sub(/\.eb$/, "", m); sub(/-/, "/", m)
        printf "%s{\"easyconfig\":\"%s\",\"module\":\"%s\",\"closure\":[%s\"%s\"]}", (n++ ? "," : ""), $1, m, need[$1], m }' \
      "$D/missing.txt" "$out/shard-01.list")
    if [ -n "${STUB_SHARD_PLAN_JSON+x}" ]; then
      printf '%s' "$STUB_SHARD_PLAN_JSON" > "$out/plan.json"
    else
      printf '{"prelude":null,"shards":[{"name":"shard-01","file":"shard-01.list"}],"lines":[%s]}\n' "$lines" > "$out/plan.json"
    fi;;
  stack-from-commit)
    printf '{}\n';;
esac
exit 0
"""

KEEP_LOGS_STUB = r"""#!/bin/sh
case "$1" in
  --version) echo "eb-keep-logs 0.6.0"; exit 0;;
  -h|--help) echo "  eb-keep-logs rotate ROOT --compress-after DAYS [--delete-after DAYS] [--lock-timeout SECONDS]"; exit 0;;
esac
echo "$*" >> "$STUB_DIR/keeplogs.calls"
if [ "$1" = rotate ] && [ "${STUB_ROTATE_EXIT:-0}" = 75 ]; then
  echo "eb-keep-logs: another rotate holds the lock $2/.eb-keep-logs-rotate.lock; gave up after 0 s (--lock-timeout)" >&2
  exit 75
fi
exit 0
"""

JOB_DIR_SRUN = r"""#!/bin/sh
D="${STUB_DIR:?}"
job=$(( $(cat "$D/srun.jobs" 2>/dev/null || echo 0) + 1 ))
echo "$job" > "$D/srun.jobs"
phase=
while [ $# -gt 0 ]; do
  case $1 in
    --job-name=*) phase=${1##*-} ;;
    -*) ;;
    *) break ;;
  esac
  shift
done
for a; do case $a in rebuild-set|shard) phase=$a ;; esac; done
dir="$D/local/alice.$job"
[ -n "${STUB_NO_JOB_DIR:-}" ] && [ "$phase" = "$STUB_NO_JOB_DIR" ] || mkdir -p "$dir"
SLURM_JOB_ID=$job SLURM_JOB_USER=alice "$@"
code=$?
rm -rf "$dir"
exit "$code"
"""


def bin_path(name: str) -> Path:
    """Locate one compiled Zig binary under test."""
    env_key = f"EB_PIPELINE_TEST_BIN_{name.upper().replace('-', '_')}"
    override = os.environ.get(env_key)
    if override:
        p = Path(override)
        assert p.is_file(), f"{env_key}={p} does not exist"
        return p
    bin_dir = os.environ.get("EB_PIPELINE_TEST_BIN_DIR")
    if bin_dir:
        candidate = Path(bin_dir) / name
        if candidate.is_file():
            return candidate
    candidate = REPO_ROOT / "zig-out" / "bin" / name
    assert candidate.is_file(), f"missing binary {candidate}; run `zig build` first"
    return candidate


def clean_env(
    extra: Mapping[str, str | None] | None = None,
    *,
    strip_eessi: bool = True,
    strip_pipeline_vars: bool = False,
) -> dict[str, str]:
    """Build a subprocess environment with host EESSI/EB_PIPELINE leakage controlled."""
    env = dict(os.environ)
    if strip_eessi:
        for k in list(env):
            if k.startswith("EESSI_"):
                env.pop(k, None)
    if strip_pipeline_vars:
        for k in list(env):
            if k.startswith("EB_PIPELINE_"):
                env.pop(k, None)
    if extra:
        for k, v in extra.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
    return env


def run_bin(
    name: str,
    args: Sequence[str | bytes | os.PathLike[str]],
    *,
    env: Mapping[str, str | None] | None = None,
    cwd: Path | str | None = None,
    input_text: str | None = None,
    strip_eessi: bool = True,
    strip_pipeline_vars: bool = True,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[str]:
    """Run a compiled Zig binary and return text stdout/stderr."""
    cmd = [os.fspath(bin_path(name)), *(os.fspath(a) for a in args)]
    return subprocess.run(
        cmd,
        cwd=cwd,
        env=clean_env(env, strip_eessi=strip_eessi, strip_pipeline_vars=strip_pipeline_vars),
        input=input_text,
        stdin=None if input_text is not None else subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def run_bin_bytes(
    name: str,
    args: Sequence[str | bytes | os.PathLike[str]],
    *,
    env: Mapping[str, str | None] | None = None,
    cwd: Path | str | None = None,
    stdout: int | object = subprocess.PIPE,
    stderr: int | object = subprocess.PIPE,
    timeout: float = 30.0,
) -> subprocess.CompletedProcess[bytes]:
    """Run a compiled Zig binary returning raw bytes (supports non-UTF-8 argv/paths)."""
    cmd = [os.fsencode(bin_path(name)), *(os.fsencode(a) for a in args)]
    return subprocess.run(
        cmd,
        cwd=cwd,
        env=clean_env(env, strip_eessi=True, strip_pipeline_vars=True),
        stdin=subprocess.DEVNULL,
        stdout=stdout,
        stderr=stderr,
        timeout=timeout,
    )


def memory_limit_mib() -> int:
    """The smallest memory limit in MiB that the kernel sets for this process."""
    meminfo = Path("/proc/meminfo").read_text(encoding="ascii")
    limits = [int(line.split()[1]) // 1024 for line in meminfo.splitlines() if line.startswith("MemTotal:")]
    for line in Path("/proc/self/cgroup").read_text(encoding="utf-8").splitlines():
        if not line.startswith("0::/") or "/.." in line:
            continue
        group = Path("/sys/fs/cgroup") / line.removeprefix("0::/")
        for folder in (group, *group.parents[: -3]):
            limit = folder / "memory.max"
            if limit.is_file() and limit.read_text(encoding="ascii").strip() != "max":
                limits.append(int(limit.read_text(encoding="ascii")) >> 20)
    return min(limits)


def write_exec(path: Path, text: str) -> Path:
    """Atomically write an executable script so concurrent forks never hit ETXTBSY."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    tmp_path = Path(tmp_name)
    try:
        os.write(fd, text.encode("utf-8"))
        os.fchmod(fd, 0o755)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, path)
    finally:
        if fd >= 0:
            os.close(fd)
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)
    return path


def closed_stdout_fd() -> int:
    """Return a write pipe fd whose read end is closed (triggers EPIPE on write)."""
    r_fd, w_fd = os.pipe()
    os.close(r_fd)
    return w_fd


def set_revision(path: Path, rev: int) -> None:
    """Set the CVMFS user.revision extended attribute on path."""
    os.setxattr(path, b"user.revision", str(rev).encode("ascii"))


def hold_lock(path: Path, *, posix: bool = False):
    """Acquire an advisory flock(2) or POSIX F_SETLK write lock in-process."""
    f = open(path, "a+b")
    if posix:
        # Linux struct flock: l_type(h), l_whence(h), l_start(q), l_len(q), l_pid(i)
        flock_struct = struct.pack("hhqqi", fcntl.F_WRLCK, os.SEEK_SET, 0, 0, 0)
        fcntl.fcntl(f.fileno(), fcntl.F_SETLK, flock_struct)
    else:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    return f


class LockHolder:
    """Advisory flock(2) lock held by a dedicated child process until released."""

    def __init__(self, path: Path, *, shared: bool = False) -> None:
        mode = "--shared" if shared else "--exclusive"
        script = (
            'exec 9>>"$1" || exit 98; '
            'flock "$2" --timeout 20 9 || exit 99; '
            "echo held; exec cat >/dev/null"
        )
        self._proc = subprocess.Popen(
            ["sh", "-c", script, "lock-holder", str(path), mode],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        assert self._proc.stdout is not None
        line = self._proc.stdout.readline()
        assert line == "held\n", f"lock holder failed on {path}: {line!r}"

    def release(self) -> None:
        if self._proc.poll() is None:
            self._proc.kill()
            self._proc.wait(timeout=5)

    def __enter__(self) -> LockHolder:
        return self

    def __exit__(self, *_exc: object) -> None:
        self.release()


class ReadyFifo:
    """Named pipe opened O_RDWR so tests synchronize with stubs without polling."""

    def __init__(self, path: Path) -> None:
        os.mkfifo(path, 0o600)
        self.path = path
        self._fd = os.open(path, os.O_RDWR)

    def wait(self) -> None:
        try:
            data = os.read(self._fd, 1)
            assert len(data) == 1, "ready fifo closed before signal byte"
        finally:
            os.close(self._fd)
            self._fd = -1

    def close(self) -> None:
        if self._fd >= 0:
            os.close(self._fd)
            self._fd = -1


def eessi_vars(t: SiteFixture, version: str) -> dict[str, str]:
    """Environment variables mimicking a loaded EESSI stack against t.eessi_modules()."""
    return {
        "EESSI_VERSION": version,
        "EESSI_SOFTWARE_SUBDIR": "x86_64/generic",
        "EESSI_MODULEPATH": str(t.eessi_modules()),
        "STUB_EB_INSTALL": "1",
    }


@dataclass
class SiteFixture:
    """Temporary site.toml + stub toolchain directory matching tests/common/mod.rs."""

    root: Path
    site: Path
    stubs: Path

    @classmethod
    def create(cls, root: Path, extra: str = "") -> SiteFixture:
        stubs = root / "stubs"
        stubs.mkdir(parents=True, exist_ok=True)
        write_exec(stubs / "eb", EB_STUB)
        write_exec(stubs / "eb-keep-logs", KEEP_LOGS_STUB)
        write_exec(stubs / "eb-stack", EB_STACK_STUB)
        r = str(root)
        s = str(stubs)
        extra_sub = extra.replace("@ROOT@", r)
        site_toml = f"""
schema_version = 1
kind = "site"
[site]
name = "t"
[site.tools.eb_keep_logs]
bin = "{s}/eb-keep-logs"
min_version = "0.2"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[[targets]]
name = "gpu"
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
[logs.rotate]
compress_after_days = 3
{extra_sub}
"""
        site_path = root / "site.toml"
        site_path.write_text(site_toml, encoding="utf-8")
        return cls(root=root, site=site_path, stubs=stubs)

    def run_dir(self, stamp: str = STAMP) -> Path:
        return self.root / "logs" / stamp

    def summary(self, stamp: str = STAMP) -> dict:
        p = self.run_dir(stamp) / "summary.json"
        return json.loads(p.read_text(encoding="utf-8"))

    def eessi_modules(self) -> Path:
        return self.root / "eessi" / "modules" / "all"

    def eessi_module(self, name: str, version: str) -> None:
        mod_root = self.root / "eessi" / "software" / name / version
        eb_dir = mod_root / "easybuild"
        eb_dir.mkdir(parents=True, exist_ok=True)
        (eb_dir / f"{name}-{version}.eb").write_text("", encoding="utf-8")
        logs = sum(1 for _ in eb_dir.iterdir())
        (eb_dir / f"easybuild-{name}-{version}-{logs}.log").write_text("", encoding="utf-8")
        mod_dir = self.eessi_modules() / name
        mod_dir.mkdir(parents=True, exist_ok=True)
        (mod_dir / f"{version}.lua").write_text(
            f'help([==[{name}]==])\nlocal root = "{mod_root}"\n',
            encoding="utf-8",
        )

    def remove_eessi_module(self, name: str, version: str) -> None:
        (self.eessi_modules() / name / f"{version}.lua").unlink()

    def deps(self, rows: Sequence[tuple[str, str, str, str]]) -> None:
        text = "".join(f"{d}\t{c}\t{k}\t{e}\n" for d, c, k, e in rows)
        (self.root / "deps.tsv").write_text(text, encoding="utf-8")

    def watch_state(self, target: str) -> dict:
        p = self.root / "install" / ".eb-pipeline-watch" / f"{target}.json"
        return json.loads(p.read_text(encoding="utf-8"))

    def calls(self, tool: str) -> str:
        p = self.root / f"{tool}.calls"
        return p.read_text(encoding="utf-8") if p.exists() else ""

    def with_job_dirs(self, srun_script: str = JOB_DIR_SRUN) -> Path:
        srun_bin = write_exec(self.stubs / "srun", srun_script)
        local = self.root / "local"
        text = (
            self.site.read_text(encoding="utf-8")
            .replace('kind = "local"', f'kind = "slurm"\nlaunch = "{srun_bin}"')
            .replace(
                f'build_path = "{self.root}/build"',
                f'job_dir = "{local}/{{user}}.{{job}}"\nbuild_path = "{{job_dir}}/build"',
            )
        )
        self.site.write_text(text, encoding="utf-8")
        return local

    def eb_pipeline(
        self,
        args: Sequence[str],
        *,
        env: Mapping[str, str | None] | None = None,
        cwd: Path | str | None = None,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        path = f"{self.stubs}:{os.environ.get('PATH', '')}"
        merged: dict[str, str | None] = {
            "PATH": path,
            "STUB_DIR": str(self.root),
            "EB_PIPELINE_LOG_STAMP": None,
            "EB_PIPELINE_RUN_ID": None,
        }
        if env:
            merged.update(env)
        return run_bin(
            "eb-pipeline",
            args,
            env=merged,
            cwd=cwd,
            strip_eessi=True,
            strip_pipeline_vars=False,
            timeout=timeout,
        )

    def run(
        self,
        target: str,
        stamp: str,
        list_text: str,
        *,
        extra: Sequence[str] = (),
        env: Mapping[str, str | None] | None = None,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        list_path = self.root / f"list-{target}.txt"
        list_path.write_text(list_text, encoding="utf-8")
        result_path = self.root / f"result-{target}.json"
        args = [
            "run",
            "--site",
            str(self.site),
            "--list",
            str(list_path),
            "--target",
            target,
            "--build-type",
            "production",
            "--log-stamp",
            stamp,
            "--result",
            str(result_path),
            *extra,
        ]
        return self.eb_pipeline(args, env=env, timeout=timeout)

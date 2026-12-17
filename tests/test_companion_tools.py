"""Black-box CLI tests for the companion Zig binaries.

Ports the Rust integration contracts for eb-admin-report, eb-junit,
eb-shard-weights, eb-retry-list, and eb-test-map. Real eb-stack runs stay
in test_real_eb_stack.py.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

from helpers import REPO_ROOT, closed_stdout_fd, run_bin, run_bin_bytes, write_exec

MISSING = object()

CLASSIFIER_STUB = r"""#!/bin/sh
log="$4"
if grep -q "command not found" "$log"; then
  printf '{"jobs":[{"class":"infra","sub_class":"source"}]}\n'
elif grep -q "Checksum verification failed" "$log"; then
  printf '{"jobs":[{"class":"real-failure","sub_class":"checksum"}]}\n'
elif grep -q "Couldn't find file" "$log"; then
  printf '{"jobs":[{"class":"real-failure","sub_class":"source"}]}\n'
elif grep -q "Sanity check FAILED" "$log"; then
  printf '{"jobs":[{"class":"real-failure","sub_class":"sanity"}]}\n'
elif grep -q "Killed process" "$log"; then
  printf '{"jobs":[{"class":"real-failure","sub_class":"install"}]}\n'
else
  printf '{"jobs":[{"class":"real-failure","sub_class":"unknown"}]}\n'
fi
"""

NOT_FOUND = "bash: eb: command not found\n"

EMPTY_JUNIT_XML = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<testsuites name="eb-pipeline" tests="0" failures="0" errors="0" skipped="0" time="0.000">\n'
    '  <testsuite name="example/cpu" tests="0" failures="0" errors="0" skipped="0" time="0.000" hostname="cpu">\n'
    "    <properties>\n"
    '      <property name="schema_version" value="1"/>\n'
    '      <property name="site" value="example"/>\n'
    '      <property name="target" value="cpu"/>\n'
    '      <property name="build_type" value="production"/>\n'
    '      <property name="run_id" value="nightly"/>\n'
    '      <property name="exit_code" value="0"/>\n'
    "    </properties>\n"
    "  </testsuite>\n"
    "</testsuites>\n"
)

EMPTY_REFRAME_XML = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<testsuites name="eb-pipeline" tests="0" failures="0" errors="0" skipped="0" time="0.000">\n'
    '  <testsuite name="reframe/cluster/cpu/foss" tests="0" failures="0" errors="0" skipped="0" time="0.000" hostname="cpu">\n'
    "    <properties>\n"
    '      <property name="source" value="reframe-report"/>\n'
    '      <property name="report" value="reframe.json"/>\n'
    '      <property name="run_index" value="1"/>\n'
    '      <property name="system" value="cluster"/>\n'
    '      <property name="partition" value="cpu"/>\n'
    '      <property name="environ" value="foss"/>\n'
    '      <property name="report_version" value="4.8"/>\n'
    "    </properties>\n"
    "  </testsuite>\n"
    "</testsuites>\n"
)

U64_MAX = "18446744073709551615"

RUN1_SUMMARY = r"""{
  "schema_version": 1,
  "kind": "summary",
  "tool": "eb-pipeline 0.3.0",
  "site": "example",
  "run": "20261116_010000",
  "updated_at": "2026-11-16T01:10:00Z",
  "exit_code": 0,
  "status": "success",
  "targets": [
    {
      "name": "zen4",
      "command": "run",
      "build_type": "production",
      "run_id": "r1",
      "list": "b.list",
      "log_dir": "/tmp/logs/20261116_010000/zen4",
      "started_at": "2026-11-16T01:00:00Z",
      "ended_at": "2026-11-16T01:10:00Z",
      "duration_seconds": 50.0,
      "exit_code": 0,
      "status": "success",
      "counts": {"success": 1},
      "phases": [],
      "packages": [
        {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "module": "FFTW/3.3.10-GCC-13.2.0", "unit": "all", "phase": "build", "status": "success", "duration_seconds": 40.0, "log": "/tmp/a.log"}
      ]
    }
  ]
}
"""

RUN2_SUMMARY = r"""{
  "schema_version": 1,
  "kind": "summary",
  "tool": "eb-pipeline 0.3.0",
  "site": "example",
  "run": "20261117_010000",
  "updated_at": "2026-11-17T01:10:00Z",
  "exit_code": 0,
  "status": "success",
  "targets": [
    {
      "name": "zen2",
      "command": "run",
      "build_type": "production",
      "run_id": "r2a",
      "list": "b.list",
      "log_dir": "/tmp/logs/20261117_010000/zen2",
      "started_at": "2026-11-17T01:00:00Z",
      "ended_at": "2026-11-17T01:05:00Z",
      "duration_seconds": 99.0,
      "exit_code": 0,
      "status": "success",
      "counts": {"success": 1},
      "phases": [],
      "packages": [
        {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "module": "FFTW/3.3.10-GCC-13.2.0", "unit": "all", "phase": "build", "status": "success", "duration_seconds": 99.0, "log": "/tmp/b.log"}
      ]
    },
    {
      "name": "zen4",
      "command": "run",
      "build_type": "production",
      "run_id": "r2b",
      "list": "b.list",
      "log_dir": "/tmp/logs/20261117_010000/zen4",
      "started_at": "2026-11-17T01:00:00Z",
      "ended_at": "2026-11-17T01:10:00Z",
      "duration_seconds": 20.0,
      "exit_code": 0,
      "status": "success",
      "counts": {"success": 1},
      "phases": [],
      "packages": [
        {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "module": "FFTW/3.3.10-GCC-13.2.0", "unit": "all", "phase": "build", "status": "success", "duration_seconds": 20.0, "log": "/tmp/c.log"}
      ]
    }
  ]
}
"""

STUB_BOTH = r"""#!/bin/sh
printf '%s\n' "$*" >> "$CALLS"
case "$2" in
  bot-classify)
    class=$(cat "$4")
    printf '{"jobs":[{"class":"real-failure","sub_class":"%s"}]}\n' "$class"
    ;;
  oom)
    easystack=
    prev=
    for arg in "$@"; do
      if [ "$prev" = --easystack ]; then
        easystack=$arg
      fi
      prev=$arg
    done
    printf 'EASYSTACK\n' >> "$CALLS"
    cat "$easystack" >> "$CALLS"
    if grep -q 'Big.eb' "$easystack"; then
      printf '%s\n' 'Big.eb may run out of memory on x86_64/amd/zen4 (label): 10.0 GiB, the job has 1.0 GiB'
      printf '%s\n' 'oom=1 fits=0 builds=1 nodes=1'
    elif grep -q 'Parent.eb' "$easystack"; then
      printf '%s\n' 'Dep.eb may run out of memory on x86_64/amd/zen4 (label): 9.0 GiB, the job has 1.0 GiB (required by Parent.eb)'
      printf '%s\n' 'oom=1 fits=0 builds=1 nodes=1'
    else
      printf '%s\n' 'oom=0 fits=1 builds=1 nodes=1'
    fi
    ;;
  *)
    echo "unexpected $*" >&2
    exit 9
    ;;
esac
"""


def _package_version() -> str:
    text = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    assert match is not None, "could not find .version in build.zig.zon"
    return match.group(1)


def _path_env(bin_dir: Path) -> dict[str, str | None]:
    return {
        "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
        "EB_STACK_BIN": None,
    }


def _install_stub(directory: Path, text: str) -> Path:
    bin_dir = directory / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    return write_exec(bin_dir / "eb-stack", text)


def _assert_ok(proc: subprocess.CompletedProcess[str], stdout: str | None = None) -> str:
    assert proc.returncode == 0, proc.stderr
    assert proc.stderr == "", proc.stderr
    if stdout is not None:
        assert proc.stdout == stdout
    return proc.stdout


def _assert_usage(
    proc: subprocess.CompletedProcess[str],
    needle: str | None = None,
    *,
    code: int = 2,
    exact: str | None = None,
) -> str:
    assert proc.returncode == code, proc.stderr
    assert proc.stdout == ""
    if exact is not None:
        assert proc.stderr == exact
    if needle is not None:
        assert needle in proc.stderr, proc.stderr
    return proc.stderr


def _write_json(path: Path, payload: object) -> None:
    path.write_text(json.dumps(payload), encoding="utf-8")


def _junit_result(exit_code: int, lines: str) -> str:
    return (
        "{\n"
        '  "schema_version": 1,\n'
        '  "kind": "result",\n'
        '  "site": "example",\n'
        '  "target": "cpu",\n'
        '  "build_type": "production",\n'
        '  "run_id": "nightly",\n'
        f'  "exit_code": {exit_code},\n'
        f"  \"lines\": [{lines}]\n"
        "}\n"
    )


def _mkfifo(path: Path) -> None:
    os.mkfifo(path, 0o600)


def _non_utf8_join(directory: Path, name: bytes) -> bytes:
    return os.path.join(os.fsencode(directory), name)


def _run_closed_stdout(name: str, args: list[str], env: dict[str, str] | None = None):
    fd = closed_stdout_fd()
    try:
        return run_bin_bytes(name, args, env=env, stdout=fd, timeout=10)
    finally:
        os.close(fd)


def _run_full_stdout(name: str, args: list[str], env: dict[str, str] | None = None):
    with open("/dev/full", "wb", buffering=0) as full:
        return run_bin_bytes(name, args, env=env, stdout=full, timeout=10)


def _canonical_stdout_error(stderr: str) -> str:
    marker = "cannot write stdout:"
    found = [line[line.find(marker) :] for line in stderr.splitlines() if marker in line]
    assert found, stderr
    return found[-1]


def _faulty_stderr(closed_pipe: bool):
    if closed_pipe:
        return closed_stdout_fd()
    return open("/dev/full", "wb", buffering=0)


def _close_fault(fault) -> None:
    if isinstance(fault, int):
        os.close(fault)
    else:
        fault.close()


def _admin_result(path: Path, lines: list[dict[str, object]]) -> None:
    _write_json(
        path,
        {
            "kind": "result",
            "site": "eessi",
            "target": "zen4",
            "build_type": "production",
            "run_id": "run",
            "exit_code": 1,
            "lines": lines,
        },
    )


def _report_on_failures(tmp_path: Path, specs: list[object]) -> str:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    write_exec(bin_dir / "eb-stack", CLASSIFIER_STUB)
    payload_lines: list[dict[str, object]] = []
    for index, spec in enumerate(specs):
        line: dict[str, object] = {
            "easyconfig": f"L{index}.eb",
            "phase": "build",
            "unit": "all",
            "status": "failed",
            "exit_code": 1,
        }
        if spec is not None:
            log = tmp_path / f"line-{index}.log"
            if spec is not MISSING:
                log.write_text(str(spec), encoding="utf-8")
            line["log"] = str(log)
        payload_lines.append(line)
    result = tmp_path / "result.json"
    _admin_result(result, payload_lines)
    proc = run_bin(
        "eb-admin-report",
        ["--result", str(result)],
        env=_path_env(bin_dir),
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout


# ---------------------------------------------------------------------------
# eb-admin-report
# ---------------------------------------------------------------------------


def test_admin_report_classifier_signatures(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    write_exec(bin_dir / "eb-stack", CLASSIFIER_STUB)
    logs = [
        (
            "missing-source.log",
            "== ERROR: Couldn't find file zlib-9.9.9.tar.gz anywhere, and downloading it didn't work either.\n",
            "missing-source.eb",
            "sources",
        ),
        (
            "bad-checksum.log",
            "== ERROR: Checksum verification failed for source file zlib-1.3.1.tar.gz\n",
            "bad-checksum.eb",
            "sources",
        ),
        (
            "bad-sanity.log",
            "== FAILED: Sanity check FAILED for easyblock 'ConfigureMake': no files in /tmp/install/lib\n",
            "bad-sanity.eb",
            "build",
        ),
        (
            "oom-kill.log",
            "kernel: Killed process 12345 (python3) total-vm:999999kB\n",
            "oom-kill.eb",
            "build",
        ),
    ]
    lines = []
    for name, text, easyconfig, phase in logs:
        log = tmp_path / name
        log.write_text(text, encoding="utf-8")
        lines.append(
            {
                "easyconfig": easyconfig,
                "phase": phase,
                "unit": "all",
                "status": "failed",
                "exit_code": 1,
                "log": str(log),
            }
        )
    result = tmp_path / "result.json"
    _write_json(
        result,
        {
            "kind": "result",
            "site": "eessi",
            "target": "zen4",
            "build_type": "production",
            "run_id": "run-20261119",
            "exit_code": 1,
            "started_at": "2026-11-19T00:00:00Z",
            "ended_at": "2026-11-19T00:10:00Z",
            "counts": {"failed": 4},
            "lines": lines,
        },
    )
    proc = run_bin("eb-admin-report", ["--result", str(result)], env=_path_env(bin_dir))
    report = _assert_ok(proc)
    assert "Failure signatures (eb-stack bot-classify)" in report
    assert "| real-failure/source | 1 |" in report
    assert "| real-failure/checksum | 1 |" in report
    assert "| real-failure/sanity | 1 |" in report
    assert "| real-failure/install | 1 |" in report
    assert "Systemic infrastructure failure: `no`" in report


def test_admin_report_marks_shared_command_path_as_systemic(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    write_exec(bin_dir / "eb-stack", CLASSIFIER_STUB)
    log = tmp_path / "missing-eb.log"
    log.write_text("bash: eb: command not found\n", encoding="utf-8")
    result = tmp_path / "result.json"
    _write_json(
        result,
        {
            "kind": "result",
            "site": "eessi",
            "target": "zen4",
            "build_type": "production",
            "run_id": "run",
            "exit_code": 1,
            "counts": {"failed": 2},
            "lines": [
                {
                    "easyconfig": "A.eb",
                    "phase": "build",
                    "unit": "all",
                    "status": "failed",
                    "exit_code": 127,
                    "log": str(log),
                },
                {
                    "easyconfig": "B.eb",
                    "phase": "build",
                    "unit": "all",
                    "status": "failed",
                    "exit_code": 127,
                    "log": str(log),
                },
            ],
        },
    )
    proc = run_bin("eb-admin-report", ["--result", str(result)], env=_path_env(bin_dir))
    report = _assert_ok(proc)
    assert "Systemic infrastructure failure: `yes`" in report
    assert "Infrastructure class: `command-path`" in report


def test_admin_report_mixed_cause_is_not_systemic(tmp_path: Path) -> None:
    report = _report_on_failures(
        tmp_path,
        [
            NOT_FOUND,
            NOT_FOUND,
            "== ERROR: Checksum verification failed for source file zlib-1.3.1.tar.gz\n",
        ],
    )
    assert "Systemic infrastructure failure: `no`" in report
    assert "Infrastructure class" not in report


def test_admin_report_missing_log_field_is_not_systemic(tmp_path: Path) -> None:
    report = _report_on_failures(tmp_path, [NOT_FOUND, NOT_FOUND, None])
    assert "Systemic infrastructure failure: `no`" in report


def test_admin_report_unreadable_log_is_unknown(tmp_path: Path) -> None:
    report = _report_on_failures(tmp_path, [NOT_FOUND, MISSING])
    assert "Systemic infrastructure failure: `unknown`" in report
    assert "L1.eb: cannot read" in report
    assert "`eb-retry-list --refuse-systemic-failure` stops on them too" in report


def test_admin_report_single_failure_is_not_systemic(tmp_path: Path) -> None:
    report = _report_on_failures(tmp_path, [NOT_FOUND])
    assert "Systemic infrastructure failure: `no`" in report


def test_admin_report_fifo_log_is_noted_and_does_not_block(tmp_path: Path) -> None:
    log = tmp_path / "line.log"
    _mkfifo(log)
    result = tmp_path / "result.json"
    _admin_result(
        result,
        [
            {
                "easyconfig": "A.eb",
                "phase": "build",
                "unit": "all",
                "status": "failed",
                "exit_code": 1,
                "log": str(log),
            }
        ],
    )
    proc = run_bin("eb-admin-report", ["--result", str(result)], timeout=5)
    assert proc.returncode == 0, proc.stderr
    assert f"- A.eb: cannot read `{log}`: not a regular file" in proc.stdout
    assert "log tail" not in proc.stdout


def test_admin_report_reads_non_utf8_result_path(tmp_path: Path) -> None:
    result = _non_utf8_join(tmp_path, b"res\xffult.json")
    payload = json.dumps(
        {
            "kind": "result",
            "site": "eessi",
            "target": "zen4",
            "build_type": "production",
            "run_id": "run",
            "exit_code": 1,
            "lines": [
                {
                    "easyconfig": "A.eb",
                    "phase": "build",
                    "unit": "all",
                    "status": "success",
                }
            ],
        }
    ).encode()
    with open(result, "wb") as handle:
        handle.write(payload)
    joined = b"--result=" + result
    for args in ([b"--result", result], [joined]):
        proc = run_bin_bytes("eb-admin-report", args, timeout=10)
        assert proc.returncode == 0, proc.stderr
        assert b"All lines succeeded." in proc.stdout


def test_admin_report_refuses_non_utf8_argument() -> None:
    proc = run_bin_bytes("eb-admin-report", [b"--b\xffd"], timeout=10)
    err = proc.stderr.decode("utf-8", errors="replace")
    assert proc.returncode == 2, err
    assert "eb-admin-report: argument is not valid UTF-8: `--b\ufffdd`" in err
    assert "panicked" not in err


def test_admin_report_result_env_flag_and_output_alias(tmp_path: Path) -> None:
    good = tmp_path / "good.json"
    _admin_result(
        good,
        [{"easyconfig": "A.eb", "phase": "build", "unit": "all", "status": "success"}],
    )
    missing = tmp_path / "missing.json"
    from_env = run_bin("eb-admin-report", [], env={"EB_PIPELINE_RESULT": str(good)})
    from_flag = run_bin(
        "eb-admin-report",
        ["--result", str(good)],
        env={"EB_PIPELINE_RESULT": str(missing)},
    )
    assert from_env.returncode == 0, from_env.stderr
    assert "All lines succeeded." in from_env.stdout
    assert from_flag.returncode == 0, from_flag.stderr
    assert from_flag.stdout == from_env.stdout

    required = run_bin("eb-admin-report", [])
    _assert_usage(required, "--result is required")

    out = tmp_path / "report.md"
    out.write_text("old\n", encoding="utf-8")
    old_inode = out.stat().st_ino
    before = good.read_bytes()
    written = run_bin("eb-admin-report", ["--result", str(good), "--out", str(out)])
    assert written.returncode == 0, written.stderr
    assert written.stdout == ""
    assert written.stderr == ""
    assert out.stat().st_ino != old_inode
    assert "All lines succeeded." in out.read_text(encoding="utf-8")
    assert good.read_bytes() == before

    alias = tmp_path / "alias.json"
    os.symlink(good, alias)
    before = good.read_bytes()
    refused = run_bin("eb-admin-report", ["--result", str(good), "--out", str(alias)])
    _assert_usage(refused, "--result and --out must name different files")
    assert good.read_bytes() == before


def test_admin_report_help_version_and_stdout_write_errors(tmp_path: Path) -> None:
    expected_version = f"eb-admin-report {_package_version()}\n"
    for flag in ("-h", "--help"):
        help_proc = run_bin("eb-admin-report", [flag])
        assert "--result FILE" in _assert_ok(help_proc)
    for flag in ("-V", "--version"):
        ver_proc = run_bin("eb-admin-report", [flag])
        assert _assert_ok(ver_proc) == expected_version

    result = tmp_path / "result.json"
    _admin_result(
        result,
        [{"easyconfig": "A.eb", "phase": "build", "unit": "all", "status": "success"}],
    )
    cases = (
        (["--result", str(result)], b"cannot write the report:"),
        (["--help"], b"cannot write help:"),
        (["--version"], b"cannot write version:"),
    )
    for args, marker in cases:
        closed = _run_closed_stdout("eb-admin-report", args)
        assert closed.returncode == 0, (args, closed.stderr)
        full = _run_full_stdout("eb-admin-report", args)
        assert full.returncode == 2, (args, full.stderr)
        assert marker in full.stderr, (args, full.stderr)
        for closed_pipe in (False, True):
            fault = _faulty_stderr(closed_pipe)
            full_fd = os.open("/dev/full", os.O_WRONLY)
            try:
                both = run_bin_bytes(
                    "eb-admin-report",
                    args,
                    stdout=full_fd,
                    stderr=fault,
                    timeout=10,
                )
            finally:
                os.close(full_fd)
                _close_fault(fault)
            assert both.returncode == 2, (args, closed_pipe, both.returncode)


# ---------------------------------------------------------------------------
# eb-junit
# ---------------------------------------------------------------------------


def test_junit_help_and_version() -> None:
    help_proc = run_bin("eb-junit", ["--help"])
    text = _assert_ok(help_proc)
    assert "eb-junit [--result FILE]... [--reframe-report FILE]... [--out FILE]" in text
    assert "--reframe-report FILE" in text
    assert "--property NAME=VALUE" in text
    assert "--fail-on-failure" in text
    assert "Exit 0 means the report was" in text

    expected = f"eb-junit {_package_version()}\n"
    for flag in ("-V", "--version"):
        version = run_bin("eb-junit", [flag])
        assert _assert_ok(version) == expected


def test_junit_docs_pages_name_eb_junit() -> None:
    root = REPO_ROOT / "docs" / "orgmode"
    for rel in (
        "howto/publish-a-junit-report.org",
        "reference/junit.org",
        "reference/cli.org",
    ):
        page = (root / rel).read_text(encoding="utf-8")
        assert "eb-junit" in page, rel
        assert "--reframe-report" in page, rel
        assert "--property" in page, rel
    howto = (root / "howto/index.org").read_text(encoding="utf-8")
    assert "publish-a-junit-report" in howto
    reference = (root / "reference/index.org").read_text(encoding="utf-8")
    assert "\n   junit\n" in reference


def test_junit_empty_result_bytes_and_fail_on_failure(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(_junit_result(0, ""), encoding="utf-8")
    output = run_bin("eb-junit", ["--result", str(path)])
    assert _assert_ok(output) == EMPTY_JUNIT_XML
    gated = run_bin("eb-junit", ["--result", str(path), "--fail-on-failure"])
    assert _assert_ok(gated) == EMPTY_JUNIT_XML


def test_junit_result_env_falls_back_and_flag_wins(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(_junit_result(0, ""), encoding="utf-8")
    from_env = run_bin("eb-junit", [], env={"EB_PIPELINE_RESULT": str(path)})
    from_flag = run_bin(
        "eb-junit",
        ["--result", str(path)],
        env={"EB_PIPELINE_RESULT": str(tmp_path / "wrong.json")},
    )
    assert from_env.returncode == 0, from_env.stderr
    assert from_flag.returncode == 0, from_flag.stderr
    assert from_env.stdout == from_flag.stdout == EMPTY_JUNIT_XML
    assert from_env.stderr == from_flag.stderr == ""


def test_junit_reframe_empty_report(tmp_path: Path) -> None:
    (tmp_path / "reframe.json").write_text(
        "{\n"
        '  "report_version": "4.8",\n'
        '  "runs": [\n'
        "    {\n"
        '      "system": "cluster",\n'
        '      "partition": "cpu",\n'
        '      "environ": "foss",\n'
        '      "testcases": []\n'
        "    }\n"
        "  ]\n"
        "}\n",
        encoding="utf-8",
    )
    proc = run_bin(
        "eb-junit",
        ["--reframe-report", "reframe.json"],
        cwd=tmp_path,
        env={"EB_PIPELINE_RESULT": "wrong.json"},
    )
    assert _assert_ok(proc) == EMPTY_REFRAME_XML


def test_junit_reframe_cases_and_fail_on_failure(tmp_path: Path) -> None:
    report = tmp_path / "reframe.json"
    report.write_text(
        "{\n"
        '  "report_version": "4.8",\n'
        '  "runs": [\n'
        "    {\n"
        '      "system": "cluster",\n'
        '      "partition": "cpu",\n'
        '      "environ": "foss",\n'
        '      "testcases": [\n'
        '        {"name": "checks/ok", "result": "success", "time_total": 0.5},\n'
        '        {"name": "checks/wait", "result": "skipped", "fail_reason": "maint"},\n'
        '        {"name": "checks/fail", "result": "failure", "fail_reason": "wrong answer"}\n'
        "      ]\n"
        "    }\n"
        "  ]\n"
        "}\n",
        encoding="utf-8",
    )
    proc = run_bin("eb-junit", ["--reframe-report", str(report)])
    xml = _assert_ok(proc)
    assert 'name="reframe/cluster/cpu/foss"' in xml
    assert 'name="checks/ok"' in xml
    assert '<skipped message="skipped">' in xml
    assert '<failure type="failure" message="failure">' in xml
    gated = run_bin("eb-junit", ["--reframe-report", str(report), "--fail-on-failure"])
    assert gated.returncode == 1
    assert gated.stdout == xml
    assert gated.stderr == ""


def test_junit_result_statuses_and_atomic_out(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    raw = _junit_result(
        1,
        '{"easyconfig":"Ok-1.0.eb","unit":"all","phase":"build","status":"success","log":"logs/ok.log","duration_seconds":0.5},'
        '{"easyconfig":"Bad.eb","unit":"all","phase":"build","status":"failed","exit_code":1,"log":"logs/bad.log"},'
        '{"easyconfig":"Skip.eb","unit":"all","phase":"build","status":"skipped","note":"held"},'
        '{"easyconfig":"No.eb","unit":"all","phase":"build","status":"refused","exit_code":78}',
    )
    path.write_text(raw, encoding="utf-8")
    out = tmp_path / "junit.xml"
    out.write_text("complete old report\n", encoding="utf-8")
    old_inode = out.stat().st_ino
    proc = run_bin("eb-junit", ["--result", str(path), "--out", str(out)])
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout == ""
    assert proc.stderr == ""
    assert out.stat().st_ino != old_inode
    assert path.read_text(encoding="utf-8") == raw
    xml = out.read_text(encoding="utf-8")
    assert 'tests="4" failures="2" errors="0" skipped="1"' in xml
    assert '<testcase name="cpu/Ok-1.0.eb" classname="example/cpu" file="Ok-1.0.eb" time="0.500"/>' in xml
    assert "logs/ok.log" not in xml
    assert '<failure type="failed" message="failed">' in xml
    assert "log: logs/bad.log" in xml
    assert '<skipped message="skipped">' in xml
    assert "note: held" in xml
    assert '<failure type="refused" message="refused">' in xml

    gated = run_bin("eb-junit", ["--result", str(path), "--fail-on-failure"])
    assert gated.returncode == 1
    assert gated.stderr == ""
    assert 'tests="4" failures="2"' in gated.stdout

    only_skip = tmp_path / "skip.json"
    only_skip.write_text(
        _junit_result(
            0,
            '{"easyconfig":"Skip.eb","unit":"all","phase":"build","status":"skipped"}',
        ),
        encoding="utf-8",
    )
    skip_gate = run_bin("eb-junit", ["--result", str(only_skip), "--fail-on-failure"])
    assert skip_gate.returncode == 0, skip_gate.stderr
    assert 'failures="0"' in skip_gate.stdout
    assert 'skipped="1"' in skip_gate.stdout


def test_junit_fail_on_failure_writes_the_report_before_exiting_one(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(
        _junit_result(
            1,
            '{"easyconfig":"Bad.eb","unit":"all","phase":"build","status":"failed","exit_code":1}',
        ),
        encoding="utf-8",
    )
    default = run_bin("eb-junit", ["--result", str(path)])
    assert default.returncode == 0
    assert default.stderr == ""
    gated = run_bin("eb-junit", ["--result", str(path), "--fail-on-failure"])
    assert gated.returncode == 1
    assert gated.stdout == default.stdout
    assert gated.stderr == ""
    report = tmp_path / "junit.xml"
    gated_file = run_bin(
        "eb-junit",
        ["--result", str(path), "--out", str(report), "--fail-on-failure"],
    )
    assert gated_file.returncode == 1
    assert gated_file.stdout == ""
    assert gated_file.stderr == ""
    assert report.read_bytes() == default.stdout.encode()


def test_junit_custom_properties_apply_to_every_suite(tmp_path: Path) -> None:
    (tmp_path / "result.json").write_text(_junit_result(0, ""), encoding="utf-8")
    (tmp_path / "reframe.json").write_text(
        '{"runs":[{"system":"cluster","partition":"cpu","environ":"foss","testcases":[]}]}',
        encoding="utf-8",
    )
    proc = run_bin(
        "eb-junit",
        [
            "--result",
            "result.json",
            "--reframe-report",
            "reframe.json",
            "--property",
            "pipeline=first",
            "--property",
            "site=nightly & smoke",
            "--property=pipeline=42",
            "--property",
            "empty=",
        ],
        cwd=tmp_path,
    )
    xml = _assert_ok(proc)
    assert xml.count('<property name="pipeline" value="42"/>') == 2
    assert xml.count('<property name="site" value="nightly &amp; smoke"/>') == 2
    assert xml.count('<property name="empty" value=""/>') == 2
    assert 'value="first"' not in xml
    assert 'value="example"' not in xml


def test_junit_property_separator_and_value_flag(tmp_path: Path) -> None:
    path = tmp_path / "result.json"
    path.write_text(_junit_result(0, ""), encoding="utf-8")
    missing = run_bin("eb-junit", ["--result", str(path), "--property", "pipeline"])
    _assert_usage(missing, exact="eb-junit: --property expects NAME=VALUE\n")
    needs = run_bin("eb-junit", ["--result", "--fail-on-failure"])
    _assert_usage(needs, exact="eb-junit: --result needs a value\n")
    absent = run_bin("eb-junit", [])
    _assert_usage(absent, "--result or --reframe-report is required")


def test_junit_malformed_plan_missing_and_fifo(tmp_path: Path) -> None:
    for flag, name, producer in (
        ("--result", "result.json", "eb-pipeline run"),
        ("--reframe-report", "reframe.json", "ReFrame"),
    ):
        path = tmp_path / name
        path.write_text("{", encoding="utf-8")
        proc = run_bin("eb-junit", [flag, str(path)])
        err = _assert_usage(proc)
        assert producer in err
        assert str(path) in err
        assert "invalid JSON" in err

    plan = tmp_path / "plan.json"
    plan.write_text('{"kind":"plan"}\n', encoding="utf-8")
    planned = run_bin("eb-junit", ["--result", str(plan)])
    err = _assert_usage(planned)
    assert err.startswith("eb-junit: ")
    assert "expected kind `result`, found `plan`" in err

    missing = tmp_path / "missing.json"
    gone = run_bin("eb-junit", ["--result", str(missing)])
    _assert_usage(gone, "cannot read")

    pipe = tmp_path / "input.pipe"
    _mkfifo(pipe)
    for flag in ("--result", "--reframe-report"):
        proc = run_bin("eb-junit", [flag, str(pipe)], timeout=5)
        assert proc.returncode == 2
        assert proc.stdout == ""
        assert proc.stderr == f"eb-junit: cannot read {pipe}: not a regular file\n"

    directory = tmp_path / "input.dir"
    directory.mkdir()
    as_dir = run_bin("eb-junit", ["--result", str(directory)], timeout=5)
    _assert_usage(as_dir, "cannot read")


def test_junit_output_aliases_are_refused(tmp_path: Path) -> None:
    result_path = tmp_path / "result.json"
    result_bytes = _junit_result(0, "")
    result_path.write_text(result_bytes, encoding="utf-8")
    result_alias = tmp_path / "result.xml"
    os.symlink(result_path, result_alias)
    proc = run_bin(
        "eb-junit",
        ["--result", str(result_path), "--out", str(result_alias)],
    )
    _assert_usage(proc, "--result and --out must name different files")
    assert result_path.read_text(encoding="utf-8") == result_bytes

    reframe_path = tmp_path / "reframe.json"
    reframe_bytes = '{"runs":[]}'
    reframe_path.write_text(reframe_bytes, encoding="utf-8")
    reframe_alias = tmp_path / "reframe.xml"
    os.link(reframe_path, reframe_alias)
    proc = run_bin(
        "eb-junit",
        ["--reframe-report", str(reframe_path), "--out", str(reframe_alias)],
    )
    _assert_usage(proc, "--reframe-report and --out must name different files")
    assert reframe_path.read_text(encoding="utf-8") == reframe_bytes


def test_junit_xml_names_do_not_collapse(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    _write_json(
        result,
        {
            "schema_version": 1,
            "kind": "result",
            "site": "example",
            "target": "cpu",
            "build_type": "production",
            "run_id": "nightly",
            "exit_code": 1,
            "lines": [
                {"easyconfig": "A\u0001.eb", "unit": "all", "phase": "build", "status": "failed"},
                {"easyconfig": "A\u0002.eb", "unit": "all", "phase": "build", "status": "failed"},
            ],
        },
    )
    proc = run_bin("eb-junit", ["--result", str(result)])
    xml = _assert_ok(proc)
    assert 'name="cpu/A.eb"' in xml
    assert 'name="cpu/A.eb #2"' in xml


def test_junit_non_utf8_result_path_does_not_panic(tmp_path: Path) -> None:
    missing = _non_utf8_join(tmp_path, b"bad-\x80.json")
    for args in ([b"--result", missing], [b"--result=" + missing]):
        proc = run_bin_bytes("eb-junit", args, timeout=10)
        err = proc.stderr.decode("utf-8", errors="replace")
        assert proc.returncode == 2, err
        assert "eb-junit:" in err
        assert "panicked" not in err
        assert proc.stdout == b""
    bad = tmp_path / "result.json"
    bad.write_bytes(b"{\xff")
    text = run_bin("eb-junit", ["--result", str(bad)])
    err = _assert_usage(text)
    assert "invalid JSON" in err
    assert "invalid UTF-8" in err


# ---------------------------------------------------------------------------
# eb-shard-weights
# ---------------------------------------------------------------------------


def test_shard_weights_help_version_and_docs() -> None:
    help_proc = run_bin("eb-shard-weights", ["--help"])
    text = _assert_ok(help_proc)
    assert "eb-shard-weights" in text
    assert "--min-samples" in text
    expected = f"eb-shard-weights {_package_version()}\n"
    for flag in ("-V", "--version"):
        ver_proc = run_bin("eb-shard-weights", [flag])
        assert _assert_ok(ver_proc) == expected

    root = REPO_ROOT / "docs" / "orgmode"
    for rel in ("howto/build-from-ci.org", "reference/cli.org"):
        page = (root / rel).read_text(encoding="utf-8")
        assert "eb-shard-weights" in page, rel
        assert "--weights" in page, rel
        assert "--min-samples" in page, rel


def test_shard_weights_successful_durations_are_sorted(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(
        """{
  "kind": "result",
  "target": "zen4",
  "ended_at": "2026-11-17T09:00:00Z",
  "lines": [
    {"easyconfig": "GROMACS-2024.1-foss-2023b.eb", "phase": "build", "status": "success", "duration_seconds": 124.2},
    {"easyconfig": "pigz-2.8-GCCcore-15.2.0.eb", "phase": "build", "status": "success", "duration_seconds": 0.2},
    {"easyconfig": "Broken-1.0-foss-2023b.eb", "phase": "build", "status": "failed", "duration_seconds": 3.0},
    {"easyconfig": "Skip-1.0-foss-2023b.eb", "phase": "build", "status": "skipped"},
    {"easyconfig": "FetchOnly-1.0-foss-2023b.eb", "phase": "sources", "status": "failed", "duration_seconds": 9.0}
  ]
}
""",
        encoding="utf-8",
    )
    proc = run_bin("eb-shard-weights", ["--result", str(result)])
    assert _assert_ok(proc) == "GROMACS/2024.1-foss-2023b\t125\npigz/2.8-GCCcore-15.2.0\t1\n"


def test_shard_weights_duration_and_existing_overflow(tmp_path: Path) -> None:
    for duration in ("1e300", "18446744073709551616.0"):
        result = tmp_path / f"big-{duration[:6]}.json"
        result.write_text(
            '{"kind":"result","target":"cpu","lines":[{"easyconfig":"Foo-1.0.eb","phase":"build","status":"success","duration_seconds":'
            + duration
            + "}]}",
            encoding="utf-8",
        )
        proc = run_bin("eb-shard-weights", ["--result", str(result), "--target", "cpu"])
        err = _assert_usage(proc)
        assert "lines[0].duration_seconds exceeds" in err

    for seconds in ("1e300", "18446744073709551616"):
        result = tmp_path / "empty.json"
        result.write_text('{"kind":"result","target":"cpu","lines":[]}', encoding="utf-8")
        existing = tmp_path / f"existing-{seconds[:4]}.tsv"
        existing.write_text(f"Foo/1.0\t{seconds}\n", encoding="utf-8")
        proc = run_bin(
            "eb-shard-weights",
            ["--result", str(result), "--existing", str(existing)],
        )
        err = _assert_usage(proc)
        assert "exceeds" in err
        assert seconds in err


def test_shard_weights_u64_boundary(tmp_path: Path) -> None:
    cases = (
        ("18446744073709551615", True),
        ("18446744073709551614.5", True),
        ("18446744073709551616", False),
    )
    for seconds, accepted in cases:
        result = tmp_path / "result.json"
        existing = tmp_path / "existing.tsv"
        result.write_text('{"kind":"result","target":"cpu","lines":[]}', encoding="utf-8")
        existing.write_text(f"Foo/1.0\t{seconds}\n", encoding="utf-8")
        proc = run_bin(
            "eb-shard-weights",
            ["--result", str(result), "--existing", str(existing)],
        )
        if accepted:
            assert _assert_ok(proc) == f"Foo/1.0\t{U64_MAX}\n"
        else:
            err = _assert_usage(proc)
            assert "exceeds" in err
            assert seconds in err
            assert U64_MAX in err


def test_shard_weights_env_fallback_and_flags_win(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":2.0}]}',
        encoding="utf-8",
    )
    from_env = run_bin(
        "eb-shard-weights",
        [],
        env={"EB_PIPELINE_RESULT": str(result), "EB_PIPELINE_TARGET": "cpu"},
    )
    from_flags = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--target", "cpu"],
        env={
            "EB_PIPELINE_RESULT": str(tmp_path / "wrong.json"),
            "EB_PIPELINE_TARGET": "wrong",
        },
    )
    assert _assert_ok(from_env) == "A/1.0\t2\n"
    assert _assert_ok(from_flags) == "A/1.0\t2\n"


def test_shard_weights_min_samples_is_opt_in(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    existing = tmp_path / "existing.tsv"
    result.write_text(
        """{
  "kind": "result",
  "target": "cpu",
  "ended_at": "2026-11-18T07:00:00Z",
  "lines": [
    {"easyconfig": "A-1.0.eb", "phase": "build", "status": "success", "duration_seconds": 10.0},
    {"easyconfig": "B-1.0.eb", "phase": "build", "status": "success", "duration_seconds": 12.0},
    {"easyconfig": "B-1.0.eb", "phase": "build", "status": "success", "duration_seconds": 20.0}
  ]
}
""",
        encoding="utf-8",
    )
    existing.write_text("A/1.0\t99\nKeep/1.0\t7\n", encoding="utf-8")
    default = run_bin("eb-shard-weights", ["--result", str(result)])
    assert _assert_ok(default) == "A/1.0\t10\nB/1.0\t20\n"
    sampled = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--existing", str(existing), "--min-samples", "2"],
    )
    assert _assert_ok(sampled) == "A/1.0\t99\nB/1.0\t20\nKeep/1.0\t7\n"


def test_shard_weights_duplicate_existing_modules(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    existing = tmp_path / "existing.tsv"
    result.write_text('{"kind":"result","target":"cpu","lines":[]}', encoding="utf-8")
    existing.write_text("A/1.0\t5\nA/1.0\t50\n", encoding="utf-8")
    proc = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--existing", str(existing)],
    )
    _assert_usage(proc, "line 2: module `A/1.0` was already set on line 1")


def test_shard_weights_output_alias_and_atomic_out(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result_bytes = '{\n  "kind": "result",\n  "target": "cpu",\n  "lines": []\n}\n'
    result.write_text(result_bytes, encoding="utf-8")
    output = tmp_path / "weights.tsv"
    os.symlink(result, output)
    proc = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--out", str(output)],
    )
    _assert_usage(proc, "--result and --out must name different files")
    assert result.read_text(encoding="utf-8") == result_bytes

    existing = tmp_path / "existing.tsv"
    existing.write_text("Keep/1.0\t4\n", encoding="utf-8")
    existing_alias = tmp_path / "existing.out"
    os.link(existing, existing_alias)
    proc = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--existing", str(existing), "--out", str(existing_alias)],
    )
    _assert_usage(proc, "--existing and --out must name different files")
    assert existing.read_text(encoding="utf-8") == "Keep/1.0\t4\n"

    scored = tmp_path / "scored.json"
    scored.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":2.0}]}',
        encoding="utf-8",
    )
    dest = tmp_path / "out.tsv"
    dest.write_text("OLD\n", encoding="utf-8")
    old_inode = dest.stat().st_ino
    written = run_bin("eb-shard-weights", ["--result", str(scored), "--out", str(dest)])
    assert written.returncode == 0, written.stderr
    assert written.stdout == ""
    assert written.stderr == ""
    assert dest.stat().st_ino != old_inode
    assert dest.read_text(encoding="utf-8") == "A/1.0\t2\n"


def test_shard_weights_log_root_mode_and_target(tmp_path: Path) -> None:
    logs = tmp_path / "logs"
    run1 = logs / "20261116_010000"
    run2 = logs / "20261117_010000"
    (run1 / "zen4").mkdir(parents=True)
    (run2 / "zen4").mkdir(parents=True)
    (run2 / "zen2").mkdir(parents=True)
    (logs / "20261117_020000" / "zen4").mkdir(parents=True)
    (run1 / "summary.json").write_text(RUN1_SUMMARY, encoding="utf-8")
    (run2 / "summary.json").write_text(RUN2_SUMMARY, encoding="utf-8")
    existing = tmp_path / "existing.tsv"
    existing.write_text("# seed\nFFTW/3.3.10-GCC-13.2.0\t10\nOldMod/1.0\t77\n", encoding="utf-8")
    out = tmp_path / "weights.tsv"
    proc = run_bin(
        "eb-shard-weights",
        [
            "--log-root",
            str(logs),
            "--target",
            "zen4",
            "--existing",
            str(existing),
            "--mode",
            "max",
            "--out",
            str(out),
        ],
        env={
            "EB_PIPELINE_RESULT": str(tmp_path / "wrong.json"),
            "EB_PIPELINE_TARGET": "wrong",
        },
    )
    assert proc.returncode == 0, proc.stderr
    assert out.read_text(encoding="utf-8") == "FFTW/3.3.10-GCC-13.2.0\t40\nOldMod/1.0\t77\n"

    latest = run_bin(
        "eb-shard-weights",
        [
            "--log-root",
            str(logs),
            "--target",
            "zen4",
            "--existing",
            str(existing),
            "--mode",
            "latest",
        ],
    )
    assert _assert_ok(latest) == "FFTW/3.3.10-GCC-13.2.0\t20\nOldMod/1.0\t77\n"

    mean = run_bin(
        "eb-shard-weights",
        ["--log-root", str(logs), "--target", "zen4", "--mode", "mean"],
    )
    assert _assert_ok(mean) == "FFTW/3.3.10-GCC-13.2.0\t30\n"


def test_shard_weights_invalid_inputs(tmp_path: Path) -> None:
    plan = tmp_path / "plan.json"
    bad_tsv = tmp_path / "bad.tsv"
    plan.write_text('{"kind":"plan"}\n', encoding="utf-8")
    bad_tsv.write_text("OnlyOneField\n", encoding="utf-8")
    cases = (
        [],
        ["--result", str(plan)],
        ["--result", str(plan), "--last", "5"],
        ["--log-root", str(tmp_path), "--last", "0"],
        ["--log-root", str(tmp_path), "--min-samples", "0"],
        ["--log-root", str(tmp_path), "--mode", "median"],
        ["--log-root", str(tmp_path), "--existing", str(bad_tsv)],
    )
    for args in cases:
        proc = run_bin("eb-shard-weights", args)
        assert proc.returncode == 2, (args, proc.stderr)
        assert proc.stdout == ""

    summary = tmp_path / "logs" / "20261118_230000" / "summary.json"
    summary.parent.mkdir(parents=True)
    summary.write_text("not json\n", encoding="utf-8")
    existing = tmp_path / "existing.tsv"
    existing.write_text("Keep/1.0\t7\n", encoding="utf-8")
    corrupt = run_bin(
        "eb-shard-weights",
        ["--log-root", str(tmp_path / "logs"), "--existing", str(existing)],
    )
    _assert_usage(corrupt, "summary.json")

    needs = run_bin("eb-shard-weights", ["--result", "--target", "cpu"])
    _assert_usage(needs, exact="eb-shard-weights: --result needs a value\n")


def test_shard_weights_duplicate_flags(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":1.0}]}',
        encoding="utf-8",
    )
    existing = tmp_path / "existing.tsv"
    existing.write_text("A\t1\n", encoding="utf-8")
    cases = (
        ["--result", str(result), "--out", str(tmp_path / "a.tsv"), "--out", str(tmp_path / "b.tsv")],
        ["--result", str(result), "--target", "cpu", "--target=gpu"],
        ["--result", str(result), "--mode", "max", "--mode", "mean"],
        ["--result", str(result), "--min-samples", "1", "--min-samples=2"],
        ["--result", str(result), "--existing", str(existing), "--existing", str(existing)],
        ["--log-root", str(tmp_path), "--log-root", str(tmp_path)],
        ["--log-root", str(tmp_path), "--last", "1", "--last=2"],
    )
    for args in cases:
        proc = run_bin("eb-shard-weights", args)
        _assert_usage(proc, "was given twice")


def test_shard_weights_target_filter_and_numeric_duration(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":2.0}]}',
        encoding="utf-8",
    )
    mismatch = run_bin("eb-shard-weights", ["--result", str(result), "--target", "gpu"])
    _assert_usage(mismatch, "no input data matched target `gpu`")
    matched = run_bin("eb-shard-weights", ["--result", str(result), "--target", "cpu"])
    assert _assert_ok(matched) == "A/1.0\t2\n"

    result.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":"2.0"}]}',
        encoding="utf-8",
    )
    malformed = run_bin("eb-shard-weights", ["--result", str(result)])
    _assert_usage(malformed, "lines[0].duration_seconds must be a non-negative number")

    result.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":2.0}]}',
        encoding="utf-8",
    )
    valid = run_bin("eb-shard-weights", ["--result", str(result)])
    assert _assert_ok(valid) == "A/1.0\t2\n"

    summary = tmp_path / "summary.json"
    summary.write_text(
        """{
  "schema_version": 1,
  "kind": "summary",
  "tool": "eb-pipeline 0.3.1",
  "site": "example",
  "run": "20261118_230000",
  "updated_at": "2026-11-18T23:10:00Z",
  "exit_code": 0,
  "status": "success",
  "targets": [{
    "name": "cpu",
    "command": "run",
    "build_type": "production",
    "run_id": "r1",
    "list": "build.list",
    "log_dir": "/tmp/logs/cpu",
    "started_at": "2026-11-18T23:00:00Z",
    "ended_at": "2026-11-18T23:10:00Z",
    "duration_seconds": 600.0,
    "exit_code": 0,
    "status": "success",
    "counts": {"success": 2},
    "phases": [],
    "packages": [
      {"easyconfig": "A-1.0.eb", "unit": "all", "phase": "build", "status": "success", "log": "/tmp/a.log"},
      {"easyconfig": "B-1.0.eb", "unit": "all", "phase": "build", "status": "success", "duration_seconds": 3.0, "log": "/tmp/b.log"}
    ]
  }]
}
""",
        encoding="utf-8",
    )
    missing_duration = run_bin("eb-shard-weights", ["--summary", str(summary)])
    _assert_usage(
        missing_duration,
        "targets[0].packages[0].duration_seconds must be a non-negative number",
    )


def test_shard_weights_malformed_and_non_regular_inputs(tmp_path: Path) -> None:
    for flag, name in (("--result", "result.json"), ("--summary", "summary.json")):
        path = tmp_path / name
        path.write_text("{", encoding="utf-8")
        proc = run_bin("eb-shard-weights", [flag, str(path)])
        err = _assert_usage(proc)
        assert "eb-pipeline run" in err
        assert str(path) in err
        assert "invalid JSON" in err

    result = tmp_path / "ok.json"
    result.write_text(
        '{"schema_version":1,"kind":"result","target":"cpu","exit_code":0,"lines":[]}',
        encoding="utf-8",
    )
    for kind in ("fifo", "dir"):
        existing = tmp_path / f"bad-{kind}.tsv"
        if kind == "fifo":
            _mkfifo(existing)
        else:
            existing.mkdir()
        proc = run_bin(
            "eb-shard-weights",
            ["--result", str(result), "--existing", str(existing)],
            timeout=5,
        )
        _assert_usage(proc, "cannot read")

    result_pipe = tmp_path / "result.pipe"
    _mkfifo(result_pipe)
    piped = run_bin("eb-shard-weights", ["--result", str(result_pipe)], timeout=5)
    _assert_usage(piped, "not a regular file")

    logs = tmp_path / "logs"
    run = logs / "20261118_230000"
    run.mkdir(parents=True)
    summary = run / "summary.json"
    _mkfifo(summary)
    log_root = run_bin("eb-shard-weights", ["--log-root", str(logs)], timeout=5)
    assert log_root.returncode == 2, log_root.stderr
    assert log_root.stdout == ""
    assert log_root.stderr == f"eb-shard-weights: cannot read {summary}: not a regular file\n"

    bad = tmp_path / "weights.json"
    bad.write_bytes(b"{\xff")
    utf8 = run_bin("eb-shard-weights", ["--result", str(bad)])
    err = _assert_usage(utf8)
    assert "invalid UTF-8" in err
    existing_bad = tmp_path / "bad-text.tsv"
    existing_bad.write_bytes(b"Foo/1.0\t1\n\xff\n")
    text = run_bin(
        "eb-shard-weights",
        ["--result", str(result), "--existing", str(existing_bad)],
    )
    _assert_usage(text, "stream did not contain valid UTF-8")

    missing = _non_utf8_join(tmp_path, b"bad-\x80.json")
    for args in ([b"--result", missing], [b"--result=" + missing]):
        proc = run_bin_bytes("eb-shard-weights", args, timeout=10)
        err_b = proc.stderr.decode("utf-8", errors="replace")
        assert proc.returncode == 2, err_b
        assert "eb-shard-weights:" in err_b
        assert "panicked" not in err_b
        assert proc.stdout == b""


# ---------------------------------------------------------------------------
# eb-retry-list
# ---------------------------------------------------------------------------


def _failed_result(path: Path, easyconfigs: list[str], *, exit_code: int = 1) -> None:
    _write_json(
        path,
        {
            "kind": "result",
            "exit_code": exit_code,
            "lines": [{"easyconfig": name, "status": "failed"} for name in easyconfigs],
        },
    )


def test_retry_list_default_statuses_and_exact_bytes(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    build.write_text(
        "# nightly list\n"
        "Foo-1.0-foss-2025a.eb --robot\n"
        "GpuOnly-1.0-foss-2025a.eb --only-targets=gpu\n"
        "Bar-1.0-foss-2025a.eb --robot\n"
        "Baz-1.0-foss-2025a.eb --rebuild\n"
        "Qux-1.0-foss-2025a.eb\n"
        "Tail-1.0-foss-2025a.eb --from-pr=123\n"
        "Late-1.0.eb\n",
        encoding="utf-8",
    )
    _write_json(
        result,
        {
            "kind": "result",
            "exit_code": 1,
            "deselected": [{"easyconfig": "GpuOnly-1.0-foss-2025a.eb", "unit": "all"}],
            "lines": [
                {"easyconfig": "Foo-1.0-foss-2025a.eb", "phase": "build", "status": "success"},
                {"easyconfig": "Bar-1.0-foss-2025a.eb", "phase": "sources", "status": "failed"},
                {"easyconfig": "Baz-1.0-foss-2025a.eb", "phase": "build", "status": "refused"},
                {"easyconfig": "Qux-1.0-foss-2025a.eb", "phase": "build", "status": "pending"},
                {"easyconfig": "Tail-1.0-foss-2025a.eb", "phase": "build", "status": "skipped"},
            ],
        },
    )
    proc = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build)],
        env={
            "EB_PIPELINE_RESULT": str(tmp_path / "wrong-result.json"),
            "EB_PIPELINE_LIST": str(tmp_path / "wrong-list.txt"),
            "EB_PIPELINE_TARGET": "wrong",
        },
    )
    assert _assert_ok(proc) == (
        "Bar-1.0-foss-2025a.eb --robot\n"
        "Baz-1.0-foss-2025a.eb --rebuild\n"
        "Qux-1.0-foss-2025a.eb\n"
        "Tail-1.0-foss-2025a.eb --from-pr=123\n"
        "Late-1.0.eb\n"
    )
    for status, line in (
        ("failed", "Bar-1.0-foss-2025a.eb --robot\n"),
        ("refused", "Baz-1.0-foss-2025a.eb --rebuild\n"),
        ("pending", "Qux-1.0-foss-2025a.eb\n"),
        ("skipped", "Tail-1.0-foss-2025a.eb --from-pr=123\n"),
        ("unreached", "Late-1.0.eb\n"),
    ):
        selected = run_bin(
            "eb-retry-list",
            ["--result", str(result), "--list", str(build), "--status", status],
        )
        assert _assert_ok(selected) == line, status


def test_retry_list_unmatched_easyconfig_writes_nothing(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    build.write_text("subdir/Fail-1.0.eb\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":0,"lines":[{"easyconfig":"Fail-1.0.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    proc = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    _assert_usage(proc, "recorded `easyconfig` `Fail-1.0.eb` has no matching build-list line")


def test_retry_list_env_supplies_result_and_list(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    build.write_text("Foo-1.0.eb\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Foo-1.0.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    proc = run_bin(
        "eb-retry-list",
        [],
        env={"EB_PIPELINE_RESULT": str(result), "EB_PIPELINE_LIST": str(build)},
    )
    assert _assert_ok(proc) == "Foo-1.0.eb\n"


def test_retry_list_summary_easystack_and_out_file(tmp_path: Path) -> None:
    stack = tmp_path / "stack.yml"
    summary = tmp_path / "summary.json"
    out = tmp_path / "retry.list"
    stack.write_text(
        "easyconfigs:\n"
        "  - FFTW-3.3.10-GCC-13.2.0.eb\n"
        "  - GROMACS-2024.1-foss-2023b.eb:\n"
        "      options:\n"
        "        rebuild: true\n",
        encoding="utf-8",
    )
    summary.write_text(
        """{
  "schema_version": 1,
  "kind": "summary",
  "exit_code": 1,
  "targets": [
    {
      "name": "zen2",
      "exit_code": 1,
      "packages": [
        {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "phase": "build", "status": "success"},
        {"easyconfig": "GROMACS-2024.1-foss-2023b.eb", "phase": "build", "status": "failed"}
      ]
    },
    {
      "name": "zen4",
      "exit_code": 0,
      "packages": [
        {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "phase": "build", "status": "success"},
        {"easyconfig": "GROMACS-2024.1-foss-2023b.eb", "phase": "build", "status": "success"}
      ]
    }
  ]
}
""",
        encoding="utf-8",
    )
    proc = run_bin(
        "eb-retry-list",
        [
            "--summary",
            str(summary),
            "--target",
            "zen2",
            "--list",
            str(stack),
            "--status",
            "failed",
            "--out",
            str(out),
        ],
    )
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout == ""
    assert proc.stderr == ""
    assert out.read_text(encoding="utf-8") == "GROMACS-2024.1-foss-2023b.eb --rebuild\n"
    old_inode = out.stat().st_ino

    from_env = run_bin(
        "eb-retry-list",
        ["--summary", str(summary), "--list", str(stack), "--status", "failed"],
        env={"EB_PIPELINE_TARGET": "zen2", "EB_PIPELINE_RESULT": str(tmp_path / "wrong.json")},
    )
    assert _assert_ok(from_env) == "GROMACS-2024.1-foss-2023b.eb --rebuild\n"

    cleared = run_bin(
        "eb-retry-list",
        ["--summary", str(summary), "--target", "zen4", "--list", str(stack), "--out", str(out)],
    )
    assert cleared.returncode == 0, cleared.stderr
    assert cleared.stdout == ""
    assert out.read_text(encoding="utf-8") == ""
    assert out.stat().st_ino != old_inode


def test_retry_list_yaml11_booleans_floats_and_text_spellings(tmp_path: Path) -> None:
    # yes/no/on/off are YAML 1.1 booleans. Single-letter y/n stay text.
    # 1 and 1.0 are bare flags; 1e0, +.5 and 0o20 stay PyYAML text.
    stack = tmp_path / "stack.yaml"
    result = tmp_path / "result.json"
    stack.write_text(
        "easyconfigs:\n"
        "  - Done-1.0.eb\n"
        "  - Quirk-1.0.eb:\n"
        "      options:\n"
        "        aa: 1e0\n"
        "        bb: +.5\n"
        "        cc: 0o20\n"
        "        dd: 1.0\n"
        "        ee: 0.5\n"
        "        rebuild: on\n"
        "        robot: off\n"
        "        keep: yes\n"
        "        drop: no\n"
        "        note: y\n"
        "        flag: n\n"
        "        bareone: 1\n"
        '        quoted: "1"\n'
        "        a-b: [yes, 1]\n",
        encoding="utf-8",
    )
    _write_json(
        result,
        {
            "kind": "result",
            "exit_code": 1,
            "lines": [
                {"easyconfig": "Done-1.0.eb", "status": "success"},
                {"easyconfig": "Quirk-1.0.eb", "status": "failed"},
            ],
        },
    )
    proc = run_bin("eb-retry-list", ["--result", str(result), "--list", str(stack)])
    assert _assert_ok(proc) == (
        "Quirk-1.0.eb --a-b=True,1 --aa=1e0 --bareone --bb=+.5 --cc=0o20 --dd "
        "--disable-drop --ee=0.5 --flag=n --keep --note=y --quoted=1 --rebuild "
        "--disable-robot\n"
    )

    upper = tmp_path / "stack.YML"
    upper.write_text("easyconfigs:\n  - Quirk-1.0.eb\n", encoding="utf-8")
    only = tmp_path / "only.json"
    _failed_result(only, ["Quirk-1.0.eb"])
    cased = run_bin("eb-retry-list", ["--result", str(only), "--list", str(upper)])
    assert _assert_ok(cased) == "Quirk-1.0.eb\n"

    broken = tmp_path / "bad.yml"
    broken.write_text("easyconfigs: x.eb\n", encoding="utf-8")
    refused = run_bin("eb-retry-list", ["--result", str(only), "--list", str(broken)])
    _assert_usage(refused, "`easyconfigs` is not a list")

    dup = tmp_path / "dup.yml"
    dup.write_text(
        "easyconfigs:\n"
        "  - x.eb:\n"
        "      options:\n"
        "        rebuild: true\n"
        "        rebuild: false\n",
        encoding="utf-8",
    )
    duplicated = run_bin("eb-retry-list", ["--result", str(only), "--list", str(dup)])
    _assert_usage(duplicated, 'duplicate entry with key "rebuild"')


def test_retry_list_output_aliases(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    summary = tmp_path / "summary.json"
    list_bytes = b"Retry-1.0.eb --rebuild\n"
    result_bytes = b'{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Retry-1.0.eb","status":"failed"}]}'
    summary_bytes = b'{"kind":"summary","targets":[{"name":"cpu","exit_code":1,"packages":[{"easyconfig":"Retry-1.0.eb","status":"failed"}]}]}'
    build.write_bytes(list_bytes)
    result.write_bytes(result_bytes)
    summary.write_bytes(summary_bytes)

    default = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    assert _assert_ok(default) == list_bytes.decode()

    same = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--out", str(result)],
    )
    _assert_usage(same, "--result and --out must name different files")
    assert result.read_bytes() == result_bytes

    list_link = tmp_path / "retry.list"
    os.symlink(build, list_link)
    linked = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--out", str(list_link)],
    )
    _assert_usage(linked, "--list and --out must name different files")
    assert build.read_bytes() == list_bytes

    summary_link = tmp_path / "summary.out"
    os.link(summary, summary_link)
    summary_alias = run_bin(
        "eb-retry-list",
        [
            "--summary",
            str(summary),
            "--target",
            "cpu",
            "--list",
            str(build),
            "--out",
            str(summary_link),
        ],
    )
    _assert_usage(summary_alias, "--summary and --out must name different files")
    assert summary.read_bytes() == summary_bytes

    _write_json(
        result,
        {
            "kind": "result",
            "exit_code": 1,
            "list": str(build),
            "lines": [{"easyconfig": "Retry-1.0.eb", "status": "failed"}],
        },
    )
    recorded = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--recorded-list", "--out", str(build)],
    )
    _assert_usage(recorded, "--list and --out must name different files")
    assert build.read_bytes() == list_bytes


def test_retry_list_require_lines_and_non_integer_exit(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    out = tmp_path / "retry.list"
    build.write_text("Done-1.0.eb --robot\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":0,"lines":[{"easyconfig":"Done-1.0.eb","status":"success"}]}',
        encoding="utf-8",
    )
    default = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    assert _assert_ok(default) == ""
    required = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--out", str(out), "--require-lines"],
    )
    assert required.returncode == 1
    assert required.stdout == ""
    assert required.stderr == ""
    assert out.read_bytes() == b""

    build.write_text("Retry-1.0.eb --rebuild\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Retry-1.0.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    kept = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--require-lines"],
    )
    assert _assert_ok(kept) == "Retry-1.0.eb --rebuild\n"

    result.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Retry-1.0.eb","status":"failed","exit_code":"oops"}]}',
        encoding="utf-8",
    )
    ignored = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    assert _assert_ok(ignored) == "Retry-1.0.eb --rebuild\n"


def test_retry_list_resume_skips(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    summary = tmp_path / "summary.json"
    build.write_text("Already-1.0.eb --robot\nFailed-1.0.eb --rebuild\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":1,"lines":['
        '{"easyconfig":"Already-1.0.eb","status":"skipped",'
        '"note":"resumed: the unit succeeded and its outputs are still present"},'
        '{"easyconfig":"Failed-1.0.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    summary.write_text(
        '{"kind":"summary","targets":[{"name":"cpu","exit_code":1,"packages":['
        '{"easyconfig":"Already-1.0.eb","status":"skipped",'
        '"reason":"resumed: the unit succeeded and its outputs are still present"},'
        '{"easyconfig":"Failed-1.0.eb","status":"failed"}]}]}',
        encoding="utf-8",
    )
    for args in (
        ["--result", str(result), "--list", str(build)],
        ["--summary", str(summary), "--target", "cpu", "--list", str(build)],
    ):
        proc = run_bin("eb-retry-list", args)
        assert _assert_ok(proc) == "Failed-1.0.eb --rebuild\n"
    explicit = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--status", "skipped"],
    )
    assert _assert_ok(explicit) == "Already-1.0.eb --robot\n"


def test_retry_list_systemic_guard(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    missing = tmp_path / "missing.log"
    checksum = tmp_path / "checksum.log"
    build.write_text("MissingSource-1.0.eb\nBadChecksum-1.0.eb\n", encoding="utf-8")
    missing.write_text(
        "== FAILED: Installation ended unsuccessfully: Couldn't find file MissingSource-1.0.tar.gz\n"
        "ERROR: Installation of MissingSource-1.0.eb failed: Couldn't find file MissingSource-1.0.tar.gz anywhere, and downloading it didn't work either...\n",
        encoding="utf-8",
    )
    checksum.write_text(
        "== FAILED: Installation ended unsuccessfully: Checksum verification for /tmp/ebp-real-failures/sources/GoodPayload-1.0.tar.gz using aaaaaaaaaa failed.\n"
        "ERROR: Installation of BadChecksum-1.0.eb failed: Checksum verification for /tmp/ebp-real-failures/sources/GoodPayload-1.0.tar.gz failed.\n",
        encoding="utf-8",
    )
    _write_json(
        result,
        {
            "kind": "result",
            "exit_code": 1,
            "lines": [
                {
                    "easyconfig": "MissingSource-1.0.eb",
                    "status": "failed",
                    "exit_code": 1,
                    "log": str(missing),
                },
                {
                    "easyconfig": "BadChecksum-1.0.eb",
                    "status": "failed",
                    "exit_code": 1,
                    "log": str(checksum),
                },
            ],
        },
    )
    stub = _install_stub(
        tmp_path,
        r"""#!/bin/sh
if [ "$2" != bot-classify ]; then
  echo "unexpected $*" >&2
  exit 9
fi
if grep -q "Checksum verification" "$4"; then
  printf '{"jobs":[{"class":"real-failure","sub_class":"checksum"}]}\n'
else
  printf '{"jobs":[{"class":"real-failure","sub_class":"source"}]}\n'
fi
""",
    )
    allowed = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--refuse-systemic-failure"],
        env=_path_env(stub.parent),
    )
    assert _assert_ok(allowed) == "MissingSource-1.0.eb\nBadChecksum-1.0.eb\n"

    one = tmp_path / "one.log"
    two = tmp_path / "two.log"
    one.write_text("eb-pipeline: line 8: exec: eb: command not found\n", encoding="utf-8")
    two.write_text("eb-pipeline: line 8: exec: eb: command not found\n", encoding="utf-8")
    infra_list = tmp_path / "infra.list"
    infra_result = tmp_path / "infra.json"
    infra_list.write_text("A.eb\nB.eb\n", encoding="utf-8")
    _write_json(
        infra_result,
        {
            "kind": "result",
            "exit_code": 1,
            "lines": [
                {"easyconfig": "A.eb", "status": "failed", "log": str(one)},
                {"easyconfig": "B.eb", "status": "failed", "log": str(two)},
            ],
        },
    )
    write_exec(
        stub.parent / "eb-stack",
        "#!/bin/sh\nprintf '{\"jobs\":[{\"class\":\"infra\",\"sub_class\":\"scheduler\"}]}\\n'\n",
    )
    refused = run_bin(
        "eb-retry-list",
        ["--result", str(infra_result), "--list", str(infra_list), "--refuse-systemic-failure"],
        env=_path_env(stub.parent),
    )
    _assert_usage(refused, "infrastructure class `command-path`")


def test_retry_list_recorded_list_and_usage(tmp_path: Path) -> None:
    build = tmp_path / "build list.txt"
    result = tmp_path / "result.json"
    summary = tmp_path / "summary.json"
    build.write_text("Done.eb --robot\nRetry.eb --rebuild\n", encoding="utf-8")
    packages = [
        {"easyconfig": "Done.eb", "status": "success"},
        {"easyconfig": "Retry.eb", "status": "failed"},
    ]
    _write_json(
        result,
        {"kind": "result", "exit_code": 1, "list": str(build), "lines": packages},
    )
    _write_json(
        summary,
        {
            "kind": "summary",
            "targets": [
                {"name": "cpu", "exit_code": 1, "list": str(build), "packages": packages}
            ],
        },
    )
    for args in (
        ["--result", str(result), "--recorded-list"],
        ["--summary", str(summary), "--target", "cpu", "--recorded-list"],
    ):
        proc = run_bin(
            "eb-retry-list",
            args,
            env={"EB_PIPELINE_LIST": str(tmp_path / "wrong.list")},
        )
        assert _assert_ok(proc) == "Retry.eb --rebuild\n"

    missing_list = run_bin("eb-retry-list", ["--result", "result.json"])
    _assert_usage(missing_list, exact="eb-retry-list: --list is required\n")

    plain = tmp_path / "plain.json"
    plain.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Retry.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    both = run_bin(
        "eb-retry-list",
        ["--result", str(plain), "--list", str(build), "--recorded-list"],
    )
    _assert_usage(both, exact="eb-retry-list: pass either --list or --recorded-list, not both\n")
    no_record = run_bin("eb-retry-list", ["--result", str(plain), "--recorded-list"])
    _assert_usage(no_record, exact="eb-retry-list: the selected record has no string `list`\n")
    needs = run_bin("eb-retry-list", ["--result", "--list", "build.list"])
    _assert_usage(needs, exact="eb-retry-list: --result needs a value\n")


def test_retry_list_sharded_order_and_early_abort(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    build.write_text(
        "Dup-1.0.eb\nA-1.0.eb --robot\nB-1.0.eb --robot\nDup-1.0.eb --rebuild\nSkipMe-1.0.eb --only-targets=other\n",
        encoding="utf-8",
    )
    result.write_text(
        """{
  "kind": "result",
  "exit_code": 1,
  "deselected": [{"easyconfig": "SkipMe-1.0.eb", "unit": "all"}],
  "lines": [
    {"easyconfig": "zlib-1.3.1.eb", "unit": "prelude", "phase": "build", "status": "success"},
    {"easyconfig": "B-1.0.eb", "unit": "shard-01", "phase": "build", "status": "failed"},
    {"easyconfig": "A-1.0.eb", "unit": "shard-02", "phase": "build", "status": "success"},
    {"easyconfig": "Dup-1.0.eb", "unit": "shard-01", "phase": "build", "status": "success"},
    {"easyconfig": "Dup-1.0.eb", "unit": "shard-02", "phase": "build", "status": "failed"}
  ]
}
""",
        encoding="utf-8",
    )
    proc = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    assert _assert_ok(proc) == "B-1.0.eb --robot\nDup-1.0.eb --rebuild\n"
    result.write_text(
        """{
  "kind": "result",
  "exit_code": 1,
  "deselected": [{"easyconfig": "SkipMe-1.0.eb", "unit": "all"}],
  "lines": []
}
""",
        encoding="utf-8",
    )
    early = run_bin("eb-retry-list", ["--result", str(result), "--list", str(build)])
    assert _assert_ok(early) == (
        "Dup-1.0.eb\nA-1.0.eb --robot\nB-1.0.eb --robot\nDup-1.0.eb --rebuild\n"
    )


def test_retry_list_invalid_inputs(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    plan = tmp_path / "plan.json"
    summary = tmp_path / "summary.json"
    build.write_text("Foo-1.0.eb\n", encoding="utf-8")
    plan.write_text('{"kind":"plan"}\n', encoding="utf-8")
    summary.write_text('{"kind":"summary","targets":[]}\n', encoding="utf-8")
    cases = (
        ["--list", str(build)],
        ["--result", str(plan), "--list", str(build)],
        ["--summary", str(summary), "--list", str(build)],
        ["--summary", str(summary), "--target", "missing", "--list", str(build)],
        ["--result", str(plan), "--summary", str(summary), "--list", str(build)],
        ["--result", str(plan), "--target", "cpu", "--list", str(build)],
        ["--result", str(plan), "--list", str(build), "--status", "bogus"],
    )
    for args in cases:
        proc = run_bin("eb-retry-list", args)
        assert proc.returncode == 2, (args, proc.stderr)
        assert proc.stdout == ""


def test_retry_list_classify_filters_and_failures(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    calls = tmp_path / "calls"
    build.write_text("Interrupted.eb\nResource.eb\nTimeout.eb\nCompile.eb\n", encoding="utf-8")
    lines = []
    for name in ("interrupted", "resource", "timeout", "compile"):
        log = tmp_path / f"{name}.log"
        log.write_text(name, encoding="utf-8")
        lines.append({"easyconfig": f"{name.title()}.eb", "status": "failed", "log": str(log)})
    _write_json(result, {"kind": "result", "exit_code": 1, "lines": lines})
    stub = _install_stub(
        tmp_path,
        r"""#!/bin/sh
printf '%s\n' "$*" >> "$CALLS"
class=$(cat "$4")
printf '{"jobs":[{"sub_class":"%s"}]}\n' "$class"
""",
    )
    proc = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--classify"],
        env={**_path_env(stub.parent), "CALLS": str(calls)},
    )
    assert _assert_ok(proc) == "Interrupted.eb\nResource.eb\nTimeout.eb\n"
    recorded = calls.read_text(encoding="utf-8")
    assert len(recorded.splitlines()) == 4
    assert all(line.startswith("stack bot-classify --json ") for line in recorded.splitlines())

    bare = tmp_path / "bare.json"
    bare.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Failed.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    one = tmp_path / "one.list"
    one.write_text("Failed.eb\n", encoding="utf-8")
    no_log = run_bin(
        "eb-retry-list",
        ["--result", str(bare), "--list", str(one), "--classify"],
    )
    _assert_usage(no_log, "no log was recorded")

    log = tmp_path / "failed.log"
    log.write_text("failure", encoding="utf-8")
    with_log = tmp_path / "with-log.json"
    _write_json(
        with_log,
        {
            "kind": "result",
            "exit_code": 1,
            "lines": [{"easyconfig": "Failed.eb", "status": "failed", "log": str(log)}],
        },
    )
    empty = tmp_path / "empty-bin"
    empty.mkdir()
    missing_tool = run_bin(
        "eb-retry-list",
        ["--result", str(with_log), "--list", str(one), "--classify"],
        env={"PATH": str(empty), "EB_STACK_BIN": None},
    )
    _assert_usage(missing_tool, "cannot run eb-stack")
    write_exec(empty / "eb-stack", "#!/bin/sh\necho 'classifier unavailable' >&2\nexit 7\n")
    failed_tool = run_bin(
        "eb-retry-list",
        ["--result", str(with_log), "--list", str(one), "--classify"],
        env={"PATH": str(empty), "EB_STACK_BIN": None},
    )
    err = _assert_usage(failed_tool)
    assert "eb-stack failed" in err
    assert "classifier unavailable" in err

    for script, message in (
        ("#!/bin/sh\nprintf 'not JSON\\n'\n", "invalid JSON"),
        ("#!/bin/sh\nprintf '{}\\n'\n", "no `jobs` array"),
        ("#!/bin/sh\nprintf '{\"jobs\":[]}\\n'\n", "classified 0 jobs"),
    ):
        write_exec(empty / "eb-stack", script)
        proc = run_bin(
            "eb-retry-list",
            ["--result", str(with_log), "--list", str(one), "--classify"],
            env={"PATH": str(empty), "EB_STACK_BIN": None},
        )
        _assert_usage(proc, message)


def _class_fixture(tmp_path: Path, entries: list[tuple[str, str]]) -> tuple[Path, Path]:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    list_text = []
    lines = []
    for name, klass in entries:
        list_text.append(f"{name} --robot\n")
        log = tmp_path / f"{klass}.log"
        log.write_text(klass, encoding="utf-8")
        lines.append({"easyconfig": name, "status": "failed", "log": str(log)})
    build.write_text("".join(list_text), encoding="utf-8")
    _write_json(result, {"kind": "result", "exit_code": 1, "lines": lines})
    return build, result


def test_retry_list_class_filter_matches_class_and_subclass(tmp_path: Path) -> None:
    build, result = _class_fixture(
        tmp_path,
        [("Fetch.eb", "source"), ("Interrupted.eb", "interrupted"), ("Compile.eb", "compile")],
    )
    calls = tmp_path / "calls"
    stub = _install_stub(tmp_path, STUB_BOTH)
    proc = run_bin(
        "eb-retry-list",
        [
            "--result",
            str(result),
            "--list",
            str(build),
            "--classify",
            "--class",
            "source,checksum",
        ],
        env={**_path_env(stub.parent), "CALLS": str(calls)},
    )
    assert _assert_ok(proc) == "Fetch.eb --robot\n"
    recorded = calls.read_text(encoding="utf-8")
    classify_lines = [line for line in recorded.splitlines() if line.startswith("stack bot-classify")]
    assert len(classify_lines) == 3

    infra_dir = tmp_path / "infra"
    infra_dir.mkdir()
    infra_list = infra_dir / "build.list"
    infra_result = infra_dir / "result.json"
    log = infra_dir / "infra.log"
    infra_list.write_text("Infra.eb\n", encoding="utf-8")
    log.write_text("infra", encoding="utf-8")
    _write_json(
        infra_result,
        {
            "kind": "result",
            "exit_code": 1,
            "lines": [{"easyconfig": "Infra.eb", "status": "failed", "log": str(log)}],
        },
    )
    infra_stub = _install_stub(
        infra_dir,
        "#!/bin/sh\nprintf '{\"jobs\":[{\"class\":\"infra\",\"sub_class\":\"scheduler\"}]}\\n'\n",
    )
    matched = run_bin(
        "eb-retry-list",
        [
            "--result",
            str(infra_result),
            "--list",
            str(infra_list),
            "--classify",
            "--class",
            "infra",
        ],
        env=_path_env(infra_stub.parent),
    )
    assert _assert_ok(matched) == "Infra.eb\n"


def test_retry_list_node_oom_warnings_and_drop(tmp_path: Path) -> None:
    build, result = _class_fixture(
        tmp_path,
        [("Big.eb", "timeout"), ("Small.eb", "timeout")],
    )
    calls = tmp_path / "calls"
    stub = _install_stub(tmp_path, STUB_BOTH)
    easyconfigs = tmp_path / "easyconfigs"
    easyconfigs.mkdir()
    env = {**_path_env(stub.parent), "CALLS": str(calls), "TMPDIR": str(tmp_path)}
    for closed_pipe in (False, True):
        fault = _faulty_stderr(closed_pipe)
        try:
            proc = run_bin_bytes(
                "eb-retry-list",
                [
                    "--result",
                    str(result),
                    "--list",
                    str(build),
                    "--classify",
                    "--node",
                    "8:1024:x86_64/amd/zen4",
                    "--easyconfigs",
                    str(easyconfigs),
                    "--arch",
                    "x86_64/amd/zen4",
                ],
                env=env,
                stderr=fault,
            )
        finally:
            _close_fault(fault)
        assert proc.returncode == 0, f"closed_pipe={closed_pipe}"
        assert proc.stdout == b"Big.eb --robot\nSmall.eb --robot\n"

    calls.write_text("", encoding="utf-8")
    warned = run_bin(
        "eb-retry-list",
        [
            "--result",
            str(result),
            "--list",
            str(build),
            "--classify",
            "--node",
            "8:1024:x86_64/amd/zen4",
            "--easyconfigs",
            str(easyconfigs),
            "--arch",
            "x86_64/amd/zen4",
        ],
        env=env,
    )
    assert warned.returncode == 0, warned.stderr
    assert warned.stdout == "Big.eb --robot\nSmall.eb --robot\n"
    assert "Big.eb may run out of memory on x86_64/amd/zen4" in warned.stderr
    assert "Small.eb" not in warned.stderr
    calls_text = calls.read_text(encoding="utf-8")
    oom = next(line for line in calls_text.splitlines() if line.startswith("stack oom "))
    parts = oom.split()
    easystack = parts[parts.index("--easystack") + 1]
    assert oom == (
        "stack oom --node 8:1024:x86_64/amd/zen4 "
        f"--easystack {easystack} --easyconfigs {easyconfigs} --arch x86_64/amd/zen4"
    )
    assert "Big.eb" in calls_text and "Small.eb" in calls_text
    generated = calls_text.split("EASYSTACK\n", 1)[1]
    assert '"robot": true' in generated or "robot: true" in generated, generated
    assert not Path(easystack).exists()

    dropped = run_bin(
        "eb-retry-list",
        [
            "--result",
            str(result),
            "--list",
            str(build),
            "--classify",
            "--node",
            "8:1024:x86_64/amd/zen4",
            "--drop-oom",
        ],
        env=env,
    )
    assert dropped.returncode == 0, dropped.stderr
    assert dropped.stdout == "Small.eb --robot\n"
    assert "may run out of memory" in dropped.stderr

    parent_dir = tmp_path / "parent"
    parent_dir.mkdir()
    parent_list, parent_result = _class_fixture(parent_dir, [("Parent.eb", "resource")])
    parent_stub = _install_stub(parent_dir, STUB_BOTH)
    parent = run_bin(
        "eb-retry-list",
        [
            "--result",
            str(parent_result),
            "--list",
            str(parent_list),
            "--classify",
            "--node",
            "4:2048",
            "--drop-oom",
        ],
        env={**_path_env(parent_stub.parent), "CALLS": str(parent_dir / "calls"), "TMPDIR": str(parent_dir)},
    )
    assert parent.returncode == 0, parent.stderr
    assert parent.stdout == ""
    assert "required by Parent.eb" in parent.stderr


def test_retry_list_oom_errors_name_the_source_list(tmp_path: Path) -> None:
    build, result = _class_fixture(tmp_path, [("Big.eb", "timeout")])
    stub = _install_stub(
        tmp_path,
        r"""#!/bin/sh
if [ "$2" = bot-classify ]; then
  printf '{"jobs":[{"sub_class":"timeout"}]}\n'
  exit 0
fi
while [ "$#" -gt 0 ]; do
  if [ "$1" = --easystack ]; then
    printf 'cannot parse %s: generated input is invalid\n' "$2" >&2
    exit 2
  fi
  shift
done
exit 64
""",
    )
    proc = run_bin(
        "eb-retry-list",
        ["--result", str(result), "--list", str(build), "--classify", "--node", "8:1024"],
        env={**_path_env(stub.parent), "TMPDIR": str(tmp_path)},
    )
    err = _assert_usage(proc)
    assert str(build) in err
    assert "generated retry easystack from" in err
    assert "/eb-retry-list-" not in err

    scripts = (
        (
            r"""#!/bin/sh
if [ "$2" = bot-classify ]; then
  printf '{"jobs":[{"sub_class":"timeout"}]}\n'
else
  echo 'oom table unreadable' >&2
  exit 4
fi
""",
            "oom table unreadable",
        ),
        (
            r"""#!/bin/sh
if [ "$2" = bot-classify ]; then
  printf '{"jobs":[{"sub_class":"timeout"}]}\n'
else
  printf 'fits=1\n'
fi
""",
            "no `oom=N` line",
        ),
        (
            r"""#!/bin/sh
if [ "$2" = bot-classify ]; then
  printf '{"jobs":[{"sub_class":"timeout"}]}\n'
else
  printf '%s\n' 'Other.eb may run out of memory on cpu (label): 2.0 GiB, the job has 1.0 GiB'
  printf '%s\n' 'oom=1 fits=0 builds=1 nodes=1'
fi
""",
            "which is not a selected line",
        ),
    )
    for script, message in scripts:
        write_exec(stub, script)
        proc = run_bin(
            "eb-retry-list",
            [
                "--result",
                str(result),
                "--list",
                str(build),
                "--classify",
                "--node",
                "8:1024",
                "--drop-oom",
            ],
            env={**_path_env(stub.parent), "TMPDIR": str(tmp_path)},
        )
        _assert_usage(proc, message)


def test_retry_list_node_usage_and_help(tmp_path: Path) -> None:
    build = tmp_path / "build.list"
    result = tmp_path / "result.json"
    build.write_text("Foo.eb\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Foo.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    cases = (
        (["--result", str(result), "--list", str(build), "--class", "timeout"], "--class requires --classify"),
        (["--result", str(result), "--list", str(build), "--node", "8:1024"], "--node requires --classify"),
        (["--result", str(result), "--list", str(build), "--drop-oom"], "--drop-oom requires --classify"),
        (
            ["--result", str(result), "--list", str(build), "--classify", "--drop-oom"],
            "--drop-oom requires --node",
        ),
        (
            ["--result", str(result), "--list", str(build), "--classify", "--easyconfigs", "/tmp/ecs"],
            "--easyconfigs requires --node",
        ),
        (
            ["--result", str(result), "--list", str(build), "--arch", "x86_64/amd/zen4"],
            "--arch requires --classify",
        ),
        (
            ["--result", str(result), "--list", str(build), "--classify", "--node", "0:1024"],
            "needs positive cores and memory",
        ),
        (
            ["--result", str(result), "--list", str(build), "--classify", "--class", "timeout,"],
            "--class needs a class name",
        ),
    )
    for args, message in cases:
        proc = run_bin("eb-retry-list", args)
        _assert_usage(proc, message)

    refused = (
        ("-4:8192", "needs positive cores and memory"),
        ("8:-512", "needs positive cores and memory"),
        ("4294967296:1024", "cores must be at most 4294967295"),
        ("8:18446744073709551616", "memory must be at most 18446744073709551615 MiB"),
        ("8:32G", "memory is not an integer number of MiB"),
        ("8:32Gi", "memory is not an integer number of MiB"),
        ("8:1e3", "memory is not an integer number of MiB"),
    )
    for node, message in refused:
        proc = run_bin(
            "eb-retry-list",
            ["--result", str(result), "--list", str(build), "--classify", "--node", node],
        )
        _assert_usage(proc, message)

    empty = tmp_path / "empty-bin"
    empty.mkdir()
    for node in ("4294967295:1", "1:18446744073709551615", "+8:+1024"):
        proc = run_bin(
            "eb-retry-list",
            ["--result", str(result), "--list", str(build), "--classify", "--node", node],
            env={"PATH": str(empty), "EB_STACK_BIN": None},
        )
        assert "must be at most" not in proc.stderr
        assert "not an integer" not in proc.stderr
        assert "needs positive" not in proc.stderr

    help_proc = run_bin("eb-retry-list", ["--help"])
    text = _assert_ok(help_proc)
    for phrase in (
        "--class",
        "--node",
        "--drop-oom",
        "--recorded-list",
        "--refuse-systemic-failure",
        "does not classify",
    ):
        assert phrase in text

    expected = f"eb-retry-list {_package_version()}\n"
    for flag in ("-V", "--version"):
        ver_proc = run_bin("eb-retry-list", [flag])
        assert _assert_ok(ver_proc) == expected


def test_retry_list_docs_name_eb_retry_list() -> None:
    root = REPO_ROOT / "docs" / "orgmode"
    for rel in ("howto/follow-runs.org", "reference/cli.org"):
        page = (root / rel).read_text(encoding="utf-8")
        for needle in (
            "eb-retry-list",
            "--result",
            "--summary",
            "--list",
            "--recorded-list",
            "--classify",
            "sub_class",
            "--node",
            "--drop-oom",
        ):
            assert needle in page, (rel, needle)
    from_eb_stack = (root / "howto/from-eb-stack.org").read_text(encoding="utf-8")
    assert "stack bot-classify" in from_eb_stack
    assert "stack oom" in from_eb_stack


def test_retry_list_duplicate_flags(tmp_path: Path) -> None:
    build = tmp_path / "list.txt"
    first = tmp_path / "first.json"
    second = tmp_path / "second.json"
    build.write_text("Want.eb\n", encoding="utf-8")
    first.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Wrong.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    second.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Want.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    cases = (
        ["--result", str(first), "--result", str(second), "--list", str(build)],
        ["--result", str(second), "--list", str(build), f"--list={build}"],
        [
            "--result",
            str(second),
            "--list",
            str(build),
            "--out",
            str(tmp_path / "a.list"),
            "--out",
            str(tmp_path / "b.list"),
        ],
        ["--summary", str(second), "--target", "cpu", "--target", "gpu"],
        ["--summary", str(first), "--summary", str(second), "--target", "cpu"],
    )
    for args in cases:
        proc = run_bin("eb-retry-list", args)
        _assert_usage(proc, "was given twice")


def test_retry_list_non_regular_and_non_utf8(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(
        '{"schema_version":1,"kind":"result","target":"cpu","exit_code":0,"lines":[]}',
        encoding="utf-8",
    )
    regular = tmp_path / "build.list"
    regular.write_text("G-1.0.eb\n", encoding="utf-8")
    for kind in ("fifo", "dir"):
        plain = tmp_path / f"bad-{kind}.list"
        yaml = tmp_path / f"bad-{kind}.yaml"
        if kind == "fifo":
            _mkfifo(plain)
            _mkfifo(yaml)
        else:
            plain.mkdir()
            yaml.mkdir()
        for path in (plain, yaml):
            proc = run_bin(
                "eb-retry-list",
                ["--result", str(result), "--list", str(path)],
                timeout=5,
            )
            _assert_usage(proc, "cannot read list")

    plain_bad = tmp_path / "bad.list"
    plain_bad.write_bytes(b"Foo-1.0.eb\n\xff\n")
    text = run_bin("eb-retry-list", ["--result", str(result), "--list", str(plain_bad)])
    _assert_usage(text, "stream did not contain valid UTF-8")
    yaml_bad = tmp_path / "bad.yaml"
    yaml_bad.write_bytes(b"easyconfigs:\n  - \xff\n")
    yaml_proc = run_bin("eb-retry-list", ["--result", str(result), "--list", str(yaml_bad)])
    _assert_usage(yaml_proc, "input is not valid UTF-8")

    missing = _non_utf8_join(tmp_path, b"bad-\x80.json")
    for args in (
        [b"--result", missing, b"--list", os.fsencode(regular)],
        [b"--result=" + missing, b"--list", os.fsencode(regular)],
    ):
        proc = run_bin_bytes("eb-retry-list", args, timeout=10)
        err = proc.stderr.decode("utf-8", errors="replace")
        assert proc.returncode == 2, err
        assert "eb-retry-list:" in err
        assert "panicked" not in err
        assert proc.stdout == b""


# ---------------------------------------------------------------------------
# eb-test-map
# ---------------------------------------------------------------------------


def _map_files(tmp_path: Path, mapping: str, listing: str) -> tuple[Path, Path]:
    mapping_path = tmp_path / "map.tsv"
    listing_path = tmp_path / "build.list"
    mapping_path.write_text(mapping, encoding="utf-8")
    listing_path.write_text(listing, encoding="utf-8")
    return mapping_path, listing_path


def test_test_map_list_env_and_result_precedence(tmp_path: Path) -> None:
    mapping, listing = _map_files(
        tmp_path,
        "GROMACS gromacs\n",
        "GROMACS-2024.1-foss-2023b.eb\n",
    )
    from_env = run_bin(
        "eb-test-map",
        ["--map", str(mapping)],
        env={"EB_PIPELINE_LIST": str(listing)},
    )
    from_flag = run_bin(
        "eb-test-map",
        ["--map", str(mapping), "--list", str(listing)],
        env={"EB_PIPELINE_RESULT": str(tmp_path / "wrong.json")},
    )
    assert _assert_ok(from_env) == "gromacs\n"
    assert _assert_ok(from_flag) == "gromacs\n"

    mapping.write_text("GROMACS gromacs\nFFTW fftw\n", encoding="utf-8")
    listing.write_text("FFTW-3.3.10-GCC-13.2.0.eb\n", encoding="utf-8")
    result = tmp_path / "result.json"
    result.write_text(
        """{
  "schema_version": 1,
  "kind": "result",
  "lines": [
    {"easyconfig": "GROMACS-2024.1-foss-2023b.eb", "status": "success", "phase": "build"}
  ]
}
""",
        encoding="utf-8",
    )
    both = run_bin(
        "eb-test-map",
        ["--map", str(mapping)],
        env={"EB_PIPELINE_LIST": str(listing), "EB_PIPELINE_RESULT": str(result)},
    )
    assert _assert_ok(both) == "gromacs\n"


def test_test_map_unmapped_toolchain_and_allow(tmp_path: Path) -> None:
    mapping, listing = _map_files(
        tmp_path,
        "GROMACS gromacs\nFFTW fftw\nGROMACS gromacs-perf\n",
        "GCCcore-13.2.0.eb\nGROMACS-2024.1-foss-2023b.eb\nFFTW-3.3.10-GCC-13.2.0.eb\n",
    )
    proc = run_bin("eb-test-map", ["--map", str(mapping), "--list", str(listing)])
    assert _assert_ok(proc) == "fftw\ngromacs\ngromacs-perf\n"
    listing.write_text("GCCcore-13.2.0.eb\nPython-3.11.5-GCCcore-12.3.0.eb\n", encoding="utf-8")
    refused = run_bin("eb-test-map", ["--map", str(mapping), "--list", str(listing)])
    err = _assert_usage(refused)
    assert "Python has no test" in err

    listing.write_text(
        "MyStack-2024a.eb\nGROMACS-2024.1-foss-2023b.eb\nMissing-1.0.eb\n",
        encoding="utf-8",
    )
    allowed = run_bin(
        "eb-test-map",
        [
            "--map",
            str(mapping),
            "--list",
            str(listing),
            "--toolchain",
            "MyStack",
            "--allow-unmapped",
        ],
    )
    assert allowed.returncode == 0, allowed.stderr
    assert allowed.stdout == "gromacs\ngromacs-perf\n"
    assert "MyStack" not in allowed.stderr
    assert "Missing has no test" in allowed.stderr
    assert "allowed" in allowed.stderr


def test_test_map_formats_usage_and_eessi_modules(tmp_path: Path) -> None:
    listing = tmp_path / "build.list"
    listing.write_text("GROMACS-2024.1-foss-2023b.eb\n", encoding="utf-8")
    missing_map = run_bin("eb-test-map", ["--list", str(listing)])
    err = _assert_usage(missing_map)
    assert "--map is required" in err
    assert "--list is required" not in err
    missing_input = run_bin("eb-test-map", [])
    _assert_usage(missing_input, "--list or --result is required")
    needs = run_bin("eb-test-map", ["--list", "--format", "text"])
    _assert_usage(needs, exact="eb-test-map: --list needs a value\n")

    listing.write_text(
        "# comment\n"
        "GCCcore-13.2.0.eb\n"
        "GROMACS-2024.1-foss-2023b.eb\n"
        "/lists/Python-3.11.5-GCCcore-12.3.0.eb\n"
        "zlib-1.3.1.eb\n"
        "libfoo-bar-1.2.eb\n"
        "GROMACS-2024.1-foss-2023b.eb\n"
        "GROMACS-2024.1-foss-2023b-CUDA-12.1.0.eb\n"
        "foss-2023b.eb\n"
        "MyStack-2024a.eb\n",
        encoding="utf-8",
    )
    modules = run_bin(
        "eb-test-map",
        [
            "--format",
            "eessi-modules",
            "--toolchain",
            "MyStack",
            "--list",
            str(listing),
            "--map",
            str(tmp_path / "missing.tsv"),
        ],
    )
    assert _assert_ok(modules) == (
        "--setvar modules=GROMACS/2024.1-foss-2023b,"
        "GROMACS/2024.1-foss-2023b-CUDA-12.1.0,"
        "Python/3.11.5-GCCcore-12.3.0,libfoo-bar/1.2,zlib/1.3.1\n"
    )
    listing.write_text("# only a toolchain\n\nGCC-13.2.0.eb\n", encoding="utf-8")
    empty = run_bin("eb-test-map", ["--format=eessi-modules", "--list", str(listing)])
    assert _assert_ok(empty) == ""

    listing.write_text("Foo-bar.eb\n", encoding="utf-8")
    no_version = run_bin(
        "eb-test-map",
        ["--format", "eessi-modules", "--list", str(listing)],
    )
    _assert_usage(no_version, "has no version")
    listing.write_text("Foo-1,2.eb\n", encoding="utf-8")
    comma = run_bin("eb-test-map", ["--format", "eessi-modules", "--list", str(listing)])
    _assert_usage(comma, "comma or a space")

    listing.write_text("GROMACS-2024.1-foss-2023b.eb --rebuild\n", encoding="utf-8")
    with_option = run_bin(
        "eb-test-map",
        ["--format", "eessi-modules", "--list", str(listing)],
    )
    assert _assert_ok(with_option) == "--setvar modules=GROMACS/2024.1-foss-2023b\n"
    listing.write_text("GROMACS-2024.1-foss-2023b.eb\n", encoding="utf-8")
    without = run_bin("eb-test-map", ["--format", "eessi-modules", "--list", str(listing)])
    assert _assert_ok(without) == with_option.stdout


def test_test_map_unknown_format_text_and_reframe_escape(tmp_path: Path) -> None:
    mapping, listing = _map_files(
        tmp_path,
        "GROMACS gromacs\n",
        "GROMACS-2024.1-foss-2023b.eb\n",
    )
    bad = run_bin(
        "eb-test-map",
        ["--map", str(mapping), "--list", str(listing), "--format", "nope"],
    )
    err = _assert_usage(bad)
    assert "unknown --format" in err
    assert "eessi-modules" in err
    assert "text" in err
    assert "reframe" in err
    text = run_bin(
        "eb-test-map",
        ["--map", str(mapping), "--list", str(listing), "--format", "text"],
    )
    assert _assert_ok(text) == "gromacs\n"

    rows = (
        (
            "GROMACS gromacs+gpu(v2)\n",
            "GROMACS-2024.1-foss-2023b.eb\n",
            "-n ^gromacs\\+gpu\\(v2\\)$\n",
        ),
        (
            "GROMACS gromacs.2024\nFFTW libstdc++\n",
            "GROMACS-2024.1-foss-2023b.eb\nFFTW-3.3.10-GCC-13.2.0.eb\n",
            "-n ^gromacs\\.2024$\n-n ^libstdc\\+\\+$\n",
        ),
    )
    for index, (map_text, list_text, want) in enumerate(rows):
        directory = tmp_path / f"reframe-{index}"
        directory.mkdir()
        (directory / "map.tsv").write_text(map_text, encoding="utf-8")
        (directory / "build.list").write_text(list_text, encoding="utf-8")
        proc = run_bin(
            "eb-test-map",
            [
                "--map",
                str(directory / "map.tsv"),
                "--list",
                str(directory / "build.list"),
                "--format",
                "reframe",
            ],
        )
        assert _assert_ok(proc) == want


def test_test_map_easystack_and_result_formats(tmp_path: Path) -> None:
    mapping = tmp_path / "map.tsv"
    stack = tmp_path / "build.yaml"
    mapping.write_text("GROMACS gromacs\nFFTW fftw\n", encoding="utf-8")
    stack.write_text(
        "easyconfigs:\n  - GROMACS-2024.1-foss-2023b.eb\n  - FFTW-3.3.10-GCC-13.2.0.eb\n",
        encoding="utf-8",
    )
    proc = run_bin("eb-test-map", ["--map", str(mapping), "--list", str(stack)])
    assert _assert_ok(proc) == "fftw\ngromacs\n"

    result = tmp_path / "result.json"
    result.write_text(
        """{
  "schema_version": 1,
  "kind": "result",
  "site": "example",
  "target": "cpu",
  "build_type": "production",
  "run_id": "nightly",
  "exit_code": 1,
  "lines": [
    {"easyconfig": "GROMACS-2024.1-foss-2023b.eb", "status": "success", "phase": "build", "unit": "all"},
    {"easyconfig": "FFTW-3.3.10-GCC-13.2.0.eb", "status": "failed", "phase": "build", "unit": "all"},
    {"easyconfig": "Missing-1.0.eb", "status": "success", "phase": "build", "unit": "all"}
  ]
}
""",
        encoding="utf-8",
    )
    mapped = run_bin(
        "eb-test-map",
        ["--map", str(mapping), "--result", str(result), "--allow-unmapped"],
    )
    assert mapped.returncode == 0, mapped.stderr
    assert mapped.stdout == "gromacs\n"
    assert "Missing has no test" in mapped.stderr
    assert "FFTW" not in mapped.stderr

    status_map = tmp_path / "status.tsv"
    status_result = tmp_path / "status.json"
    status_map.write_text("Done done-test\nResumed resumed-test\n", encoding="utf-8")
    status_result.write_text(
        """{
  "schema_version": 1,
  "kind": "result",
  "lines": [
    {"easyconfig": "Done-1.0.eb", "status": "success", "phase": "build"},
    {"easyconfig": "Resumed-2.0.eb", "status": "skipped", "phase": "build", "note": "resumed: the unit succeeded and its outputs are still present"},
    {"easyconfig": "Blocked-3.0.eb", "status": "skipped", "phase": "build", "note": "an earlier unit was refused"},
    {"easyconfig": "Failed-4.0.eb", "status": "failed", "phase": "build"}
  ]
}
""",
        encoding="utf-8",
    )
    expected = {
        "text": "done-test\n",
        "reframe": "-n ^done-test$\n",
        "eessi-modules": "--setvar modules=Done/1.0\n",
    }
    for fmt, want in expected.items():
        args = ["--result", str(status_result), "--format", fmt]
        if fmt != "eessi-modules":
            args.extend(["--map", str(status_map)])
        proc = run_bin("eb-test-map", args)
        assert _assert_ok(proc) == want
    resumed = run_bin(
        "eb-test-map",
        ["--result", str(status_result), "--format", "text", "--map", str(status_map), "--include-resumed"],
    )
    assert _assert_ok(resumed) == "done-test\nresumed-test\n"
    resumed_modules = run_bin(
        "eb-test-map",
        ["--result", str(status_result), "--format", "eessi-modules", "--include-resumed"],
    )
    assert _assert_ok(resumed_modules) == "--setvar modules=Done/1.0,Resumed/2.0\n"
    (tmp_path / "build.list").write_text("Done-1.0.eb\n", encoding="utf-8")
    needs_result = run_bin(
        "eb-test-map",
        ["--format", "eessi-modules", "--include-resumed", "--list", str(tmp_path / "build.list")],
    )
    _assert_usage(needs_result, exact="eb-test-map: --include-resumed requires --result\n")


def test_test_map_version_duplicate_flags_and_unwritable_stderr(tmp_path: Path) -> None:
    expected_version = f"eb-test-map {_package_version()}\n"
    for flag in ("-V", "--version"):
        proc = run_bin("eb-test-map", [flag])
        assert _assert_ok(proc) == expected_version

    mapping = tmp_path / "map.tsv"
    list1 = tmp_path / "l1.txt"
    list2 = tmp_path / "l2.txt"
    result = tmp_path / "result.json"
    mapping.write_text("G g\n", encoding="utf-8")
    list1.write_text("G-1.0.eb\n", encoding="utf-8")
    list2.write_text("Missing-1.0.eb\n", encoding="utf-8")
    result.write_text(
        '{"kind":"result","exit_code":0,"lines":[{"easyconfig":"G-1.0.eb","status":"success"}]}',
        encoding="utf-8",
    )
    cases = (
        ["--map", str(mapping), f"--map={mapping}", "--list", str(list1)],
        ["--map", str(mapping), "--list", str(list1), "--list", str(list2)],
        ["--map", str(mapping), "--result", str(result), f"--result={result}"],
        ["--map", str(mapping), "--list", str(list1), "--format", "text", "--format=reframe"],
    )
    for args in cases:
        proc = run_bin("eb-test-map", args)
        _assert_usage(proc, "was given twice")

    listing = tmp_path / "build.list"
    listing.write_text("GROMACS-2024.1-foss-2023b.eb\nMissing-1.0.eb\n", encoding="utf-8")
    mapping.write_text("GROMACS gromacs\n", encoding="utf-8")
    for closed_pipe in (False, True):
        for allow, expected, stdout in ((False, 2, b""), (True, 0, b"gromacs\n")):
            args = ["--map", str(mapping), "--list", str(listing)]
            if allow:
                args.append("--allow-unmapped")
            fault = _faulty_stderr(closed_pipe)
            try:
                proc = run_bin_bytes("eb-test-map", args, stderr=fault)
            finally:
                _close_fault(fault)
            assert proc.returncode == expected
            assert proc.stdout == stdout


def test_test_map_non_regular_and_non_utf8(tmp_path: Path) -> None:
    mapping = tmp_path / "map.tsv"
    mapping.write_text("G g\n", encoding="utf-8")
    for kind in ("fifo", "dir"):
        plain = tmp_path / f"bad-{kind}.list"
        yaml = tmp_path / f"bad-{kind}.yaml"
        if kind == "fifo":
            _mkfifo(plain)
            _mkfifo(yaml)
        else:
            plain.mkdir()
            yaml.mkdir()
        for path in (plain, yaml):
            proc = run_bin(
                "eb-test-map",
                ["--map", str(mapping), "--list", str(path)],
                timeout=5,
            )
            _assert_usage(proc, "cannot read")

    fifo = tmp_path / "result.json"
    _mkfifo(fifo)
    piped = run_bin(
        "eb-test-map",
        ["--map", str(mapping), "--result", str(fifo)],
        timeout=5,
    )
    _assert_usage(piped, "not a regular file")

    bad_list = tmp_path / "bad.list"
    bad_list.write_bytes(b"G-1.0.eb\n\xff\n")
    text = run_bin("eb-test-map", ["--map", str(mapping), "--list", str(bad_list)])
    _assert_usage(text, "stream did not contain valid UTF-8")
    bad_yaml = tmp_path / "bad.yaml"
    bad_yaml.write_bytes(b"easyconfigs:\n  - \xff\n")
    yaml_proc = run_bin("eb-test-map", ["--map", str(mapping), "--list", str(bad_yaml)])
    _assert_usage(yaml_proc, "input is not valid UTF-8")

    missing = _non_utf8_join(tmp_path, b"bad-\x80.json")
    listing = tmp_path / "list.txt"
    listing.write_text("Foo-1.0.eb\n", encoding="utf-8")
    for args in (
        [b"--map", missing, b"--list", os.fsencode(listing)],
        [b"--map=" + missing, b"--list", os.fsencode(listing)],
    ):
        proc = run_bin_bytes("eb-test-map", args, timeout=10)
        err = proc.stderr.decode("utf-8", errors="replace")
        assert proc.returncode == 2, err
        assert "eb-test-map:" in err
        assert "panicked" not in err
        assert proc.stdout == b""


def test_test_map_docs_howto_and_reference() -> None:
    root = REPO_ROOT / "docs" / "orgmode"
    page = (root / "howto/run-tests-for-what-you-built.org").read_text(encoding="utf-8")
    for needle in (
        "eb-test-map --map",
        "[checks]",
        "has no test",
        "--format reframe",
        "--format eessi-modules",
        "--include-resumed",
        "--setvar modules=",
    ):
        assert needle in page, needle
    reference = (root / "reference/test-map.org").read_text(encoding="utf-8")
    for needle in (
        "--format eessi-modules",
        "--include-resumed",
        "--setvar modules=",
        "set_modules",
    ):
        assert needle in reference, needle


# ---------------------------------------------------------------------------
# Shared stdout contracts
# ---------------------------------------------------------------------------


def test_companion_stdout_write_errors_and_closed_pipes(tmp_path: Path) -> None:
    result = tmp_path / "result.json"
    result.write_text(_junit_result(0, ""), encoding="utf-8")
    weights = tmp_path / "weights.json"
    weights.write_text(
        '{"kind":"result","target":"cpu","lines":[{"easyconfig":"A-1.0.eb","phase":"build","status":"success","duration_seconds":1.0}]}',
        encoding="utf-8",
    )
    retry_result = tmp_path / "retry.json"
    retry_list = tmp_path / "retry.list"
    retry_list.write_text("Want.eb\n", encoding="utf-8")
    retry_result.write_text(
        '{"kind":"result","exit_code":1,"lines":[{"easyconfig":"Want.eb","status":"failed"}]}',
        encoding="utf-8",
    )
    mapped = tmp_path / "mapped.list"
    mapped.write_text("Foo-1.0.eb\n", encoding="utf-8")
    map_tsv = tmp_path / "map.tsv"
    map_tsv.write_text("Foo foo\n", encoding="utf-8")
    reports = {
        "eb-junit": (["--result", str(result)],),
        "eb-retry-list": (["--result", str(retry_result), "--list", str(retry_list)],),
        "eb-shard-weights": (["--result", str(weights)],),
        "eb-test-map": (
            ["--list", str(mapped), "--format", "eessi-modules"],
            ["--map", str(map_tsv), "--list", str(mapped), "--format", "text"],
        ),
    }
    seen: str | None = None
    for name, report_args_list in reports.items():
        for kind_args in (*report_args_list, ["--help"], ["--version"]):
            closed = _run_closed_stdout(name, kind_args)
            assert closed.returncode == 0, (name, kind_args, closed.stderr)
            full = _run_full_stdout(name, kind_args)
            err = full.stderr.decode("utf-8", errors="replace")
            assert full.returncode == 2, (name, kind_args, err)
            message = _canonical_stdout_error(err)
            if seen is None:
                seen = message
            else:
                assert message == seen, (name, kind_args, message, seen)
            for closed_pipe in (False, True):
                fault = _faulty_stderr(closed_pipe)
                full_fd = os.open("/dev/full", os.O_WRONLY)
                try:
                    both = run_bin_bytes(
                        name,
                        kind_args,
                        stdout=full_fd,
                        stderr=fault,
                        timeout=10,
                    )
                finally:
                    os.close(full_fd)
                    _close_fault(fault)
                assert both.returncode == 2, (name, kind_args, closed_pipe, both.returncode)

    for name in ("eb-admin-report", *reports):
        for closed_pipe in (False, True):
            fault = _faulty_stderr(closed_pipe)
            try:
                proc = run_bin_bytes(name, ["--no-such-option"], stderr=fault, stdout=subprocess.DEVNULL)
            finally:
                _close_fault(fault)
            assert proc.returncode == 2, (name, closed_pipe, proc.returncode)

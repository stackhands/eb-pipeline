"""Documentation, schema-reference sync, template placeholder lint, and CI/release workflow invariants.

Replaces tests/docs.rs, tests/docs_junit.rs, tests/examples.rs,
tests/integration_smoke.rs, tests/real_eb_stack_ci.rs, and tests/release.rs
without requiring a Rust toolchain.
"""

from __future__ import annotations

import os
import re
import tomllib
from pathlib import Path

from helpers import REPO_ROOT, run_bin


ROOTS = ("/opt", "/srv", "/scratch")
FILE_EXTS = {
    "eb", "json", "toml", "list", "lock", "sh", "log", "txt",
    "py", "yaml", "yml", "cfg", "conf", "md", "gz", "tar",
}


def _path_ok(p: str) -> bool:
    return any(p == r or p.startswith(r + "/") for r in ROOTS)


def _host_ok(h: str) -> bool:
    return h == "example.org" or h.endswith(".example.org") or h == "invalid" or h.endswith(".invalid")


def _looks_like_host(t: str) -> bool:
    if "/" in t or "." not in t:
        return False
    if not all(c.isascii() and (c.islower() or c.isdigit() or c in ".-") for c in t):
        return False
    last = t.rsplit(".", 1)[-1]
    return (
        len(last) >= 2
        and all(c.isascii() and c.islower() for c in last)
        and last not in FILE_EXTS
        and not t.startswith("-")
        and not t.startswith(".")
    )


def _check_token(key: str, raw: str, out: list[str]) -> None:
    t = raw.strip("'\"()[]")
    if not t or (t.startswith("<") and t.endswith(">")):
        return
    t = t.rsplit("@", 1)[-1]
    if t.startswith("/"):
        if not _path_ok(t):
            out.append(f"{key}: path `{t}` is not under /opt, /srv or /scratch and not a placeholder")
    elif _looks_like_host(t) and not _host_ok(t):
        out.append(f"{key}: host `{t}` is not under example.org or .invalid")


def _check_value(key: str, v: str, deny: list[str], out: list[str]) -> None:
    for d in deny:
        if d in v:
            out.append(f"{key}: value contains the denied text `{d}`")
    for word in v.split():
        if "://" in word:
            rest = word.split("://", 1)[1]
            authority = re.split(r"[/?#]", rest, maxsplit=1)[0]
            host_port = authority.rsplit("@", 1)[-1]
            host = host_port.split(":", 1)[0]
            if not _host_ok(host):
                out.append(f"{key}: host `{host}` is not under example.org or .invalid")
            continue
        for raw in re.split(r"[:,=;]", word):
            _check_token(key, raw, out)


def _walk_toml(key: str, val: object, deny: list[str], out: list[str]) -> None:
    if isinstance(val, str):
        _check_value(key, val, deny, out)
    elif isinstance(val, list):
        for item in val:
            _walk_toml(key, item, deny, out)
    elif isinstance(val, dict):
        for k, child in val.items():
            kk = f"{key}.{k}" if key else k
            _walk_toml(kk, child, deny, out)


def lint_example(text: str, deny: list[str] | None = None) -> list[str]:
    out: list[str] = []
    try:
        parsed = tomllib.loads(text)
    except Exception as exc:
        return [f"not valid TOML: {exc}"]
    _walk_toml("", parsed, deny or [], out)
    return out


def _parse_schema_stdout(text: str) -> list[tuple[str, list[tuple[str, str, bool, str]]]]:
    sections: list[tuple[str, list[tuple[str, str, bool, str]]]] = []
    cur_path: str | None = None
    cur_fields: list[tuple[str, str, bool, str]] = []
    sec_re = re.compile(r"^\[(.+)\]$")
    field_re = re.compile(r"^  ([a-zA-Z0-9_<>.-]+) \(([^,]+), (required|optional)(?:, default: (.+))?\)$")

    for line in text.splitlines():
        sm = sec_re.match(line)
        if sm:
            if cur_path is not None:
                sections.append((cur_path, cur_fields))
            raw = sm.group(1)
            cur_path = "" if raw == "top level" else raw
            cur_fields = []
            continue
        fm = field_re.match(line)
        if fm and cur_path is not None:
            key, ty, req_str, default = fm.groups()
            cur_fields.append((key, ty, req_str == "required", default or ""))

    if cur_path is not None:
        sections.append((cur_path, cur_fields))
    return sections


def _section_heading(path: str) -> str:
    if not path:
        return "Top level"
    p = path.replace("<tool>", "TOOL").replace("<name>", "NAME")
    if p.endswith("[]"):
        return f"=[[{p[:-2]}]]="
    return f"=[{p.replace('[]', '')}]="


def _table_under(lines: list[str], heading: str) -> list[list[str]]:
    at = None
    for idx, ln in enumerate(lines):
        if ln.startswith("*") and ln.lstrip("*").strip() == heading:
            at = idx
            break
    assert at is not None, f"site-file.org has no heading {heading}"
    rows: list[list[str]] = []
    in_table = False
    for ln in lines[at + 1 :]:
        if ln.startswith("*"):
            break
        if ln.startswith("|"):
            in_table = True
            if ln.startswith("|-"):
                continue
            rows.append([c.strip() for c in ln.strip("|").split("|")])
        elif in_table:
            break
    return rows


def test_site_file_page_has_every_key_with_its_type_and_default() -> None:
    res = run_bin("eb-pipeline", ["schema"])
    assert res.returncode == 0, res.stderr
    sections = _parse_schema_stdout(res.stdout)
    assert len(sections) >= 30, f"parsed too few schema sections: {len(sections)}"

    lines = (REPO_ROOT / "docs/orgmode/reference/site-file.org").read_text(encoding="utf-8").splitlines()
    for path, fields in sections:
        h = _section_heading(path)
        rows = _table_under(lines, h)
        assert rows, f"no table under {h}"
        assert rows[0] == ["Key", "Type", "Default", "Meaning"], h
        keys = [r[0].replace("=", "") for r in rows[1:]]
        want = [f[0] for f in fields]
        assert keys == want, f"keys mismatch under {h}: {keys} != {want}"
        for row, (fkey, fty, freq, fdef) in zip(rows[1:], fields):
            assert row[1] == fty, f"type mismatch for {fkey} in {h}"
            expected_default = "required" if freq else fdef
            assert row[2].replace("=", "") == expected_default, f"default mismatch for {fkey} in {h}"
            assert row[3], f"{fkey} in {h} has no meaning"


def test_run_tests_howto_matches_eb_test_map_cli(tmp_path: Path) -> None:
    map_file = tmp_path / "map.tsv"
    list_file = tmp_path / "build.list"
    map_file.write_text("GROMACS gromacs\n", encoding="utf-8")
    list_file.write_text("Unmapped-1.0.eb\n", encoding="utf-8")

    r = run_bin(
        "eb-test-map",
        ["--map", str(map_file), "--list", str(list_file), "--format", "reframe", "--allow-unmapped"],
    )
    assert r.returncode == 0, r.stderr

    r_missing = run_bin("eb-test-map", [])
    assert r_missing.returncode == 2
    assert "--list or --result is required" in r_missing.stderr

    r_bad = run_bin("eb-test-map", ["--map", str(map_file), "--list", str(list_file), "--format", "bogus"])
    assert r_bad.returncode == 2
    assert "expected `text`, `reframe`, or `eessi-modules`" in r_bad.stderr

    howto = (REPO_ROOT / "docs/orgmode/howto/run-tests-for-what-you-built.org").read_text(encoding="utf-8")
    assert "applies to =--format text= only" not in howto
    assert "The format is not =text= or =eessi-modules=" not in howto
    assert "=--list or --result is required=" in howto
    assert "`text`, `reframe`, or `eessi-modules`" in howto


def test_publish_junit_howto_and_reference_match_eb_junit_cli() -> None:
    r = run_bin("eb-junit", [])
    assert r.returncode == 2
    assert "eb-junit: --result or --reframe-report is required" in r.stderr

    howto = (REPO_ROOT / "docs/orgmode/howto/publish-a-junit-report.org").read_text(encoding="utf-8")
    assert "=eb-junit: --result is required=" not in howto
    assert "=eb-junit: --result or --reframe-report is required=" in howto

    h = run_bin("eb-junit", ["--help"])
    assert h.returncode == 0
    assert "EB_PIPELINE_RESULT" in h.stdout
    ref = (REPO_ROOT / "docs/orgmode/reference/junit.org").read_text(encoding="utf-8")
    assert "=EB_PIPELINE_RESULT=" in ref


def test_clear_locks_reference_matches_help() -> None:
    help_result = run_bin("eb-pipeline", ["exec", "clear-locks", "--help"])
    assert help_result.returncode == 0, help_result.stderr
    cli = (REPO_ROOT / "docs/orgmode/reference/cli.org").read_text(encoding="utf-8")
    section = cli.split("*** exec clear-locks", 1)[1].split("\n** ", 1)[0]
    for flag in ("--squeue", "--job-name", "--site-prefix"):
        assert flag in help_result.stdout, flag
        assert f"={flag} " in section, flag
    assert "-t RUNNING,SUSPENDED,STOPPED,COMPLETING -o %i:%j" in section


def test_retry_list_reference_matches_help_on_resumed_skips() -> None:
    h = run_bin("eb-retry-list", ["--help"])
    assert h.returncode == 0
    assert "resumed:" in h.stdout
    assert "--status skipped" in h.stdout

    cli = (REPO_ROOT / "docs/orgmode/reference/cli.org").read_text(encoding="utf-8")
    section = cli.split("*** eb-retry-list", 1)[1].split("*** ", 1)[0]
    assert "resumed:" in section
    assert "=--status skipped=" in section


def test_templates_pass_check_and_hold_placeholders_only() -> None:
    templates = sorted((REPO_ROOT / "templates").glob("*.toml"))
    assert len(templates) >= 2
    deny = [s.strip() for s in os.environ.get("EB_PIPELINE_LINT_DENY", "").split(",") if s.strip()]
    for tpl in templates:
        r = run_bin("eb-pipeline", ["check", "--site", str(tpl)])
        assert r.returncode == 0, f"{tpl}: {r.stderr}"
        hits = lint_example(tpl.read_text(encoding="utf-8"), deny=deny)
        assert not hits, f"{tpl}: {hits}"


def test_placeholder_lint_catches_site_values() -> None:
    assert lint_example('p = "/home/someone/eb"')
    assert lint_example('h = "login.cluster.net"')
    assert lint_example('u = "https://git.corp.example.com/x"')
    assert lint_example('p = "/opt/eb/layout-x/cpu"', deny=["layout-x"])


def test_integration_smoke_is_scheduled_and_not_pr_check() -> None:
    workflow = (REPO_ROOT / ".github/workflows/integration-smoke.yml").read_text(encoding="utf-8")
    for needed in (
        "schedule:",
        "workflow_dispatch:",
        "eessi/github-action-eessi@834df09f7d60de47f10a7cbf59b470d69b9e2852 # v3.4.0",
        'eessi_stack_version: "2026.06"',
        "examples/integration-smoke.sh",
        "contents: read",
    ):
        assert needed in workflow, f"integration-smoke.yml lacks `{needed}`"
    assert "pull_request" not in workflow

    script = (REPO_ROOT / "examples/integration-smoke.sh").read_text(encoding="utf-8")
    for name in (
        "eessi-arch-guard",
        "eb-local",
        "eb-keep-logs",
        "eb-staged-rebuild",
        "eb-pipeline",
        "eb-cvmfs",
        "eb-stack",
        "stack shard",
        "cvmfs_server",
    ):
        assert name in script, f"examples/integration-smoke.sh lacks `{name}`"


def test_ci_real_eb_stack_job_pins_release_and_runs_real_tests() -> None:
    workflow = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    lines = workflow.splitlines()
    start = next((i for i, l in enumerate(lines) if l == "  real-eb-stack:"), None)
    assert start is not None, "ci.yml has no real-eb-stack job"
    job_lines: list[str] = []
    for ln in lines[start + 1 :]:
        if ln.startswith("  ") and not ln.startswith("   ") and ln.rstrip().endswith(":"):
            break
        job_lines.append(ln)
    job = "\n".join(job_lines)

    assert "https://github.com/stackhands/eb-stack/releases/download/v0.16.0/" in job
    sum_line = next((l for l in job_lines if "sha256sum --check" in l), None)
    assert sum_line is not None
    assert any(len(w) == 64 and all(c in "0123456789abcdefABCDEF" for c in w) for w in sum_line.split())
    assert '>> "$GITHUB_ENV"' in job
    assert 'grep -Fx "eb-stack 0.16.0"' in job
    export_idx = job.find("EB_STACK_REAL=")
    assert export_idx != -1
    test_idx = job.find("pytest")
    assert test_idx != -1 and export_idx < test_idx
    assert "tests/test_real_eb_stack.py" in job


def test_release_provenance_covers_binary_archives_and_assets() -> None:
    workflow = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    assert "x86_64-unknown-linux-gnu" in workflow
    assert "GLIBC_2.34" in workflow
    assert "eb-pipeline-guest-init" in workflow
    assert "uses: actions/attest-build-provenance@" in workflow
    attest = workflow.split("uses: actions/attest-build-provenance@", 1)[1].split("- name: draft release", 1)[0]
    assert "*.tar.xz" in attest
    assert "eb-pipeline-cli-assets.tar.gz" in attest

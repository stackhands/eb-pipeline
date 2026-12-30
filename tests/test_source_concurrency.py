"""Require two real pipeline processes to finish the same staged download."""

from pathlib import Path

import pytest

from helpers import write_exec
from test_run_and_lifecycle import RUN_EB, _setup_sources


@pytest.mark.parametrize("same", [True, False])
def test_overlapping_downloads_agree_or_leave_the_first_winner(tmp_path: Path, same: bool) -> None:
    shared = tmp_path / "shared"
    shared.mkdir()
    workers = []
    for index in (0, 1):
        path = tmp_path / str(index)
        path.mkdir()
        env = _setup_sources(path)
        env.site.write_text(
            env.site.read_text().replace(str(path / "src"), str(shared)),
            encoding="utf-8",
        )
        # Neither worker may promote until both files exist in private staging.
        barrier = r'''
  printf '%s\n' "$PAYLOAD" > "$first/s/$stem.tar.gz"
  touch "$READY"
  count=0
  while [ ! -f "$PEER" ]; do
    count=$((count+1))
    [ "$count" -lt 400 ] || exit 63
    sleep 0.025
  done
'''
        write_exec(
            env.stubs / "eb",
            RUN_EB.replace('  echo downloaded > "$first/s/$stem.tar.gz"', barrier),
        )
        payload = "downloaded" if same or index == 0 else "DOWNLOADED"
        proc = env.driver("Example-1.eb\n", {
            "STUB_EB_DOWNLOAD": "1",
            "PAYLOAD": payload,
            "READY": str(tmp_path / f"ready-{index}"),
            "PEER": str(tmp_path / f"ready-{1-index}"),
        })
        workers.append((env, proc, payload))
    results = [(env, env.finish(proc), payload) for env, proc, payload in workers]
    assert sorted(out.code for _, out, _ in results) == ([0, 0] if same else [0, 1]), [
        out.stderr for _, out, _ in results
    ]
    assert len({env.file_text("fetch.first.Example-1") for env, _, _ in results}) == 2
    dest = shared / "cpu" / "s" / "Example-1.tar.gz"
    for env, out, payload in results:
        if out.code == 0:
            assert dest.read_text() == payload + "\n"
            assert len(env.calls("eb.calls")) == 2
        else:
            assert "different content" in out.stderr
            assert env.calls("eb.calls") == ["Example-1.eb --fetch"]
    assert not list((shared / "cpu" / ".eb-pipeline-staging").iterdir())

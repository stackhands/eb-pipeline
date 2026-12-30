"""Check what a build can actually see after a cache miss, a hit or a race."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import stat

import pytest

from helpers import write_exec
from test_run_and_lifecycle import RUN_EB, RunEnv, _setup_sources


PAYLOAD = b"first source\n"
NAME = "e/Example/Example-1.tar.gz"
RECIPE = "Example-1.eb"


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def blob(cache: Path, data: bytes = PAYLOAD) -> Path:
    sha = digest(data)
    return cache / "objects" / "sha256" / sha[:2] / sha


def view(cache: Path, tree: str = "r1") -> Path:
    return cache / "views" / tree / NAME


def worker(
    root: Path,
    cache: Path,
    *,
    tree: str = "r1",
    mode: str = "read-write",
    data: bytes = PAYLOAD,
) -> RunEnv:
    root.mkdir()
    cache.mkdir(exist_ok=True, mode=0o750)
    env = _setup_sources(root)
    config = f"""
[sources.cache]
root = "{cache}"
tree = "{tree}"
mode = "{mode}"

[[sources.cache.files]]
recipe = "{RECIPE}"
name = "{NAME}"
bytes = {len(data)}
sha256 = "{digest(data)}"
"""
    env.site.write_text(
        env.site.read_text().replace(str(root / "src"), str(root / "src/{run_id}")) + config,
        encoding="utf-8",
    )
    fetch = r'''
if [ "$kind" = fetch ]; then
  first="${EASYBUILD_SOURCEPATH%%:*}"
  rest="${EASYBUILD_SOURCEPATH#*:}"
  private="${rest%%:*}"
  file=e/Example/Example-1.tar.gz
  if [ -n "${NO_NETWORK:-}" ]; then
    test -f "$private/$file" || exit 82
    cat "$private/$file" > "$D/cache-hit"
  else
    mkdir -p "$first/e/Example"
    printf '%s\n' "${PAYLOAD:-first source}" > "$first/$file"
    if [ -n "${READY:-}" ]; then
      touch "$READY"
      for n in $(seq 1 300); do
        test -f "$PEER" && break
        sleep 0.02
      done
      test -f "$PEER" || exit 83
    fi
  fi
fi
'''
    marker = 'env | grep'
    write_exec(env.stubs / "eb", RUN_EB.replace(marker, fetch + marker, 1))
    return env


def test_miss_then_offline_hit_rechecks_an_independent_private_copy(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    first = worker(tmp_path / "first", cache)
    out = first.go(RECIPE + "\n", {}, extra=["--run-id", "one"])
    assert out.code == 0, out.stderr
    assert view(cache).read_bytes() == PAYLOAD
    assert view(cache).samefile(blob(cache))
    assert stat.S_IMODE(blob(cache).stat().st_mode) == 0o440
    private = first.root / "src/one/cpu" / NAME
    assert private.read_bytes() == PAYLOAD
    assert not private.samefile(blob(cache))

    second = worker(tmp_path / "second", cache, mode="read-only", tree="r2")
    out = second.go("Main-1.eb\n", {"STUB_EB_MISSING": RECIPE, "NO_NETWORK": "1"},
                    extra=["--run-id", "two"])
    assert out.code == 0, out.stderr
    assert second.file_text("cache-hit").encode() == PAYLOAD
    assert not view(cache, "r2").exists()
    copy = second.root / "src/two/cpu" / NAME
    assert not copy.samefile(blob(cache))
    assert str(cache) not in second.file_text("env.build.Main-1")
    blob(cache).chmod(0o640)
    blob(cache).write_bytes(b"x" * len(PAYLOAD))
    assert copy.read_bytes() == PAYLOAD


def test_fallback_is_verified_and_reused_without_a_download(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    env = worker(tmp_path / "first", cache)
    old = env.root / "shared" / NAME
    old.parent.mkdir(parents=True, exist_ok=True)
    old.write_bytes(PAYLOAD)
    out = env.go(RECIPE + "\n", {"NO_NETWORK": "1"})
    assert out.code == 0, out.stderr
    assert view(cache).read_bytes() == PAYLOAD
    assert not view(cache).samefile(old)


@pytest.mark.parametrize("fault", ["digest", "length", "link", "fifo", "parent", "owner-mode"])
def test_never_feeds_bad_objects_to_the_build(tmp_path: Path, fault: str) -> None:
    cache = tmp_path / "shared"
    env = worker(tmp_path / "first", cache)
    obj = blob(cache)
    obj.parent.mkdir(parents=True)
    if fault == "link":
        target = tmp_path / "elsewhere"
        target.write_bytes(PAYLOAD)
        obj.symlink_to(target)
    elif fault == "fifo":
        os.mkfifo(obj)
    elif fault == "parent":
        moved = tmp_path / "elsewhere"
        obj.parent.rename(moved)
        obj.parent.symlink_to(moved, target_is_directory=True)
    elif fault == "owner-mode":
        cache.chmod(0o770)
    else:
        obj.write_bytes(b"x" * (len(PAYLOAD) if fault == "digest" else 1))
        obj.chmod(0o440)
    out = env.go(RECIPE + "\n", {}, extra=["--run-id", "one"])
    assert out.code != 0
    assert "source cache" in out.stderr.lower()
    assert not (env.root / "src/one/cpu" / NAME).exists()
    assert not env.calls("eb.calls")
    assert not view(cache).exists()


def test_failed_or_wrong_download_cannot_enter_the_cache(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    for issue, flags in [("failed", {"STUB_EB_FAIL": "Example-1"}), ("bad", {"PAYLOAD": "FIRST SOURCE"})]:
        env = worker(tmp_path / issue, cache)
        out = env.go(RECIPE + "\n", flags)
        assert out.code != 0, out.stderr
        assert not blob(cache).exists()
        assert not view(cache).exists()
        assert env.calls("eb.calls") == ["Example-1.eb --fetch"]
        assert not any("--fetch" not in call for call in env.calls("eb.calls"))


def test_wrong_download_can_be_retried_in_the_same_run(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    env = worker(tmp_path / "first", cache)
    args = ["--run-id", "retry"]
    bad = env.go(RECIPE + "\n", {"PAYLOAD": "FIRST SOURCE"}, extra=args)
    assert bad.code != 0 and "SourceDigestMismatch" in bad.stderr
    assert env.calls("eb.calls") == ["Example-1.eb --fetch"]
    private = env.root / "src/retry/cpu" / NAME
    assert not private.exists()
    assert not blob(cache).exists()
    assert not view(cache).exists()
    good = env.go(RECIPE + "\n", {}, extra=args)
    assert good.code == 0, good.stderr
    assert private.read_bytes() == view(cache).read_bytes() == PAYLOAD


def test_private_path_separates_run_and_target(tmp_path: Path) -> None:
    env = worker(tmp_path / "first", tmp_path / "shared")
    text = env.site.read_text()
    assert "{run_id}/{target}" in text
    env.site.write_text(text.replace("{run_id}/{target}", "{run_id}{target}"))
    out = env.go(RECIPE + "\n", {})
    assert out.code != 0 and "sources.cache" in out.stderr
    assert not env.calls("eb.calls")


@pytest.mark.parametrize("kind", ["other", "installed", "read-only", "off"])
def test_only_approved_downloads_create_entries(tmp_path: Path, kind: str) -> None:
    cache = tmp_path / "shared"
    mode = kind if kind in ("off", "read-only") else "read-write"
    env = worker(tmp_path / "first", cache, mode=mode)
    out = env.go("Other-1.eb\n" if kind == "other" else RECIPE + "\n",
                 {"STUB_EB_MISSING": "none"} if kind == "installed" else {})
    assert out.code == 0, out.stderr
    assert not list(cache.iterdir())


def cache_publishers(env: RunEnv, value: str) -> None:
    site = env.site.read_text(encoding="utf-8")
    env.site.write_text(
        site.replace("[sources.cache]\n", f"[sources.cache]\npublish_for = {value}\n"),
        encoding="utf-8",
    )


def test_nonproduction_can_fetch_and_restore_without_publishing(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    preview = worker(tmp_path / "preview", cache)
    run_type = ["--build-type", "test"]
    out = preview.go(RECIPE + "\n", {}, extra=run_type)
    assert out.code == 0, out.stderr
    assert (preview.root / "src/r1/cpu" / NAME).read_bytes() == PAYLOAD
    assert not list(cache.iterdir())

    release = worker(tmp_path / "release", cache)
    out = release.go(RECIPE + "\n", {})
    assert out.code == 0, out.stderr
    assert view(cache).samefile(blob(cache))

    replay = worker(tmp_path / "replay", cache, tree="r2")
    out = replay.go(RECIPE + "\n", {"NO_NETWORK": "1"}, extra=run_type)
    assert out.code == 0, out.stderr
    assert replay.file_text("cache-hit").encode() == PAYLOAD
    assert not view(cache, "r2").exists()


def test_explicit_build_types_replace_the_default_and_respect_mode(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    for mode, kind, allowed in [
        ("read-write", "production", False),
        ("read-only", "release", False),
        ("read-write", "release", True),
    ]:
        env = worker(tmp_path / f"{mode}-{kind}", cache, mode=mode)
        cache_publishers(env, '["verified", "release"]')
        out = env.go(RECIPE + "\n", {}, extra=["--build-type", kind])
        assert out.code == 0, out.stderr
        assert view(cache).exists() == allowed
        assert blob(cache).exists() == allowed


@pytest.mark.parametrize("values", ['"production"', "[]", '[""]', '["a", "a"]', '["*"]'])
def test_invalid_cache_publishers_fail_before_fetch(tmp_path: Path, values: str) -> None:
    cache = tmp_path / "shared"
    env = worker(tmp_path / "first", cache)
    cache_publishers(env, values)
    out = env.go(RECIPE + "\n", {})
    assert out.code != 0
    assert "publish_for" in out.stderr
    assert not list(cache.iterdir())
    assert not (env.root / "src/r1/cpu" / NAME).exists()


def test_two_simultaneous_writers_agree_on_one_object(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    workers = []
    for i in range(2):
        env = worker(tmp_path / str(i), cache)
        process = env.driver(RECIPE + "\n", {"READY": str(tmp_path / f"ready-{i}"),
                                              "PEER": str(tmp_path / f"ready-{1-i}")})
        workers.append((env, process))
    results = [env.finish(process) for env, process in workers]
    assert all(out.code == 0 for out in results), [out.stderr for out in results]
    assert view(cache).samefile(blob(cache))
    assert view(cache).read_bytes() == PAYLOAD
    assert set(p for p in cache.rglob("*") if p.is_file()) == {blob(cache), view(cache)}


def test_releases_keep_different_contents_under_the_same_name(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    for run, tree, data, success in [
        ("a", "r1", PAYLOAD, True),
        ("b", "r2", b"new source\n", True),
        ("c", "r1", b"new source\n", False),
    ]:
        env = worker(tmp_path / run, cache, tree=tree, data=data)
        out = env.go(RECIPE + "\n", {"PAYLOAD": data.decode().strip()})
        assert (out.code == 0) is success, out.stderr
    assert view(cache).read_bytes() == PAYLOAD
    assert view(cache, "r2").read_bytes() == b"new source\n"


@pytest.mark.parametrize("before,after", [
    ("{run_id}", "static"),
    ("{target}", "static"),
    ("read-write", "write-through"),
    ('tree = "r1"', 'tree = "../escape"'),
    (NAME, "x/../escape"),
    (digest(PAYLOAD), "0" * 63),
    (RECIPE, "invalid/Example-1.eb"),
])
def test_config_fails_before_dispatch(tmp_path: Path, before: str, after: str) -> None:
    env = worker(tmp_path / "first", tmp_path / "shared")
    original = env.site.read_text()
    assert before in original
    env.site.write_text(original.replace(before, after))
    out = env.go(RECIPE + "\n", {})
    assert out.code != 0, out.stderr
    assert "sources.cache" in out.stderr
    assert not env.calls("eb.calls")

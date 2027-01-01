"""A setgid publication root serves readers even when a job keeps a private umask."""

from pathlib import Path
import stat

import pytest

from test_verified_sources import NAME, PAYLOAD, RECIPE, blob, view, worker


def test_group_publication_is_complete_for_parallel_jobs(tmp_path: Path) -> None:
    cache = tmp_path / "shared"
    cache.mkdir()
    cache.chmod(0o2750)
    tasks = []
    for idx in range(2):
        env = worker(tmp_path / str(idx), cache)
        signals = {
            "READY": str(tmp_path / f"ready-{idx}"),
            "PEER": str(tmp_path / f"ready-{1 - idx}"),
        }
        tasks.append((env, env.driver(RECIPE + "\n", signals, umask_octal="077")))
    results = [env.finish(proc) for env, proc in tasks]
    assert all(out.code == 0 for out in results), [out.stderr for out in results]
    assert view(cache).samefile(blob(cache))
    assert blob(cache).read_bytes() == PAYLOAD
    files = set()
    for path in cache.rglob("*"):
        assert path.stat().st_gid == cache.stat().st_gid
        assert not path.name.startswith(".new-dir-")
        if path.is_dir():
            assert stat.S_IMODE(path.stat().st_mode) == 0o2750
        else:
            assert stat.S_IMODE(path.stat().st_mode) == 0o440
            files.add(path)
    assert files == {blob(cache), view(cache)}
    for env, _ in tasks:
        src = env.root / "src/r1/cpu" / NAME
        assert not src.samefile(blob(cache))
        assert src.parent.stat().st_mode & 0o077 == 0


@pytest.mark.parametrize("mode", [0o2700, 0o2770, 0o2755, 0o750])
def test_existing_directories_keep_their_access(tmp_path: Path, mode: int) -> None:
    cache = tmp_path / "shared"
    job = worker(tmp_path / "job", cache)
    cache.chmod(0o2750)
    folder = cache / "objects"
    folder.mkdir()
    folder.chmod(mode)
    run = job.go(RECIPE + "\n", {})
    assert run.code != 0
    assert stat.S_IMODE(folder.stat().st_mode) == mode
    assert not list(folder.iterdir())
    assert not view(cache).exists()


def test_private_cache_follows_the_job_mask(tmp_path: Path) -> None:
    cache = tmp_path / "private"
    job = worker(tmp_path / "job", cache)
    cache.chmod(0o700)
    run = job.finish(job.driver(RECIPE + "\n", umask_octal="077"))
    assert run.code == 0, run.stderr
    assert view(cache).samefile(blob(cache))
    for directory in cache.rglob("*"):
        if directory.is_dir():
            assert stat.S_IMODE(directory.stat().st_mode) == 0o700

"""Isolate downloads by run without splitting the shared read paths."""

from pathlib import Path

from test_init_targets_checks import _run_site, _stack_checks_site
from test_run_and_lifecycle import _setup_sources


def test_the_run_id_is_one_path_component_for_sources_and_data(tmp_path: Path) -> None:
    shared = tmp_path / "retained"
    shared.mkdir()
    for run_id, dirname in (("daily:8", "daily~8"), ("daily-9", "daily-9")):
        root = tmp_path / dirname
        root.mkdir()
        env = _setup_sources(root)
        env.site.write_text(
            env.site.read_text()
            .replace(str(root / "src"), str(tmp_path / "downloads/{run_id}"))
            .replace(str(root / "shared"), str(shared)),
            encoding="utf-8",
        )
        out = env.go("Example-1.eb\n", {"STUB_EB_DOWNLOAD": "1"}, extra=["--run-id", run_id])
        assert out.code == 0, out.stderr
        first = tmp_path / "downloads" / dirname / "cpu"
        assert env.file_text("fetch.first.Example-1").startswith(f"{first}/.eb-pipeline-staging/")
        assert (first / "s/Example-1.tar.gz").read_text() == "downloaded\n"
        build = env.file_text("env.build.Example-1")
        assert f"EASYBUILD_SOURCEPATH={first}:{shared}\n" in build
        assert f"EASYBUILD_SOURCEPATH_DATA={first}:{shared}\n" in build
        assert f"EB_PIPELINE_RUN_ID={run_id}\n" in build
    assert not list(shared.iterdir())


def test_stack_checks_use_only_paths_that_exist_independently_of_a_run(site_factory) -> None:
    site = _stack_checks_site(site_factory)
    site.site.write_text(
        site.site.read_text().replace(
            'source_paths = [', 'source_paths = ["/downloads/{run_id}/{target}", '
        ),
        encoding="utf-8",
    )
    listing = site.root / "stack.yml"
    listing.write_text("easyconfigs: []\n", encoding="utf-8")
    out = _run_site(site, [
        "check", "--site", site.site, "--list", listing, "--target", "cpu",
        "--stack-checks", "files",
    ])
    assert out.returncode == 0, out.stderr
    calls = site.calls("ebstack")
    assert f"--sourcepath {site.root}/sources/cpu" in calls
    assert "/downloads" not in calls

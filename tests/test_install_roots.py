"""Explicit install roots must reach both the module check and the staged exchange."""

import pytest

from test_run_and_lifecycle import RunEnv
from test_schema_plan_site import (
    MINIMAL,
    argv_of,
    materialize,
    phase,
    plan_ok,
    plan_run,
)


@pytest.mark.parametrize("node", [True, False])
@pytest.mark.parametrize(
    "options,software,modules",
    [
        (
            "--installpath-software=/shared/sw --installpath-modules=/shared/mod/",
            "/shared/sw",
            "/shared/mod",
        ),
        (
            "--installpath-modules /shared/mod --installpath-software /shared/sw",
            "/shared/sw",
            "/shared/mod",
        ),
        ("--installpath=/shared", "/shared/software", "/shared/modules"),
    ],
)
def test_install_roots_in_dispatch(tmp_path, node, options, software, modules):
    site_text = MINIMAL + "\n[rebuild]\nstaged = true\n"
    if node:
        site_text += "\n[modules.eessi]\nsite_install = true\n"
    site, listing = materialize(
        tmp_path, site_text, f"Foo-1.0.eb --rebuild {options}\n"
    )
    plan = plan_ok(site, listing, "other")
    argv = argv_of(phase(plan, "build")["commands"][0])
    assert "--roots-from-env" not in argv
    assert argv[argv.index("--module") + 1] == f"{modules}/all/Foo/1.0"
    assert argv[argv.index("--software") + 1] == software
    assert argv[argv.index("--modules") + 1] == modules
    # A missing module must still send the unmodified options to EasyBuild.
    assert argv[-len(options.split()) :] == options.split()


@pytest.mark.parametrize(
    "options",
    [
        "--installpath-software=/shared/sw",
        "--installpath-modules=/shared/mod",
        "--installpath-software= --installpath-modules=/shared/mod",
        "--installpath-software=bad --installpath-modules=/shared/mod",
        "--installpath-software=/shared/sw --installpath-modules=/shared/sw",
        "--installpath=/shared/../other",
    ],
)
def test_invalid_staged_root_overrides_are_refused(tmp_path, options):
    site, listing = materialize(
        tmp_path,
        MINIMAL + "\n[rebuild]\nstaged = true\n",
        f"Foo-1.0.eb --rebuild {options}\n",
    )
    result = plan_run(site, listing, "other")
    assert result.returncode == 78, result.stderr
    assert "installation roots" in result.stderr


def test_only_the_requested_module_tree_selects_the_exchange(tmp_path):
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    shared = tmp_path / "shared"
    modules, software = shared / "modulefiles", shared / "software"
    software.mkdir(parents=True)
    module = modules / "all/Foo/1.0.lua"
    module.parent.mkdir(parents=True)
    env.install_module("Foo/1.0.lua")
    line = (
        f"Foo-1.0.eb --rebuild --installpath-modules={modules} "
        f"--installpath-software={software}\n"
    )
    result = env.go(line)
    assert result.code == 0, result.stderr
    assert not env.calls("staged.calls")
    module.write_text("-- shared\n", encoding="utf-8")
    result = env.go(line)
    assert result.code == 0, result.stderr
    (call,) = env.calls("staged.calls")
    assert f"--modules {modules} " in call
    assert f"--software {software} " in call

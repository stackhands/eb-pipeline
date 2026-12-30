"""A hook must distinguish prefetch, direct installs and staged publication."""

from pathlib import Path

import pytest

from helpers import write_exec
from test_run_and_lifecycle import RUN_EB, RUN_STAGED, RunEnv, _setup_sources


def observe(script: str) -> str:
    # Include the chain's variable in the child environment trace.
    return script.replace("^EB_PIPELINE_", r"^EB_SITE_HOOKS=\|^EB_PIPELINE_").replace(
        'D="${STUB_DIR:?}"',
        '''D="${STUB_DIR:?}"
case "$1" in --version) ;; *)
  mode=direct
  if [ -n "${EB_PIPELINE_REBUILD_MODE_FILE:-}" ]; then
    mode=$(cat "$EB_PIPELINE_REBUILD_MODE_FILE") || exit 20
  fi
  echo "${EB_PIPELINE_STEP:-unset} ${EB_PIPELINE_EASYCONFIG:-unset} $mode" >> "$D/hook.calls"
esac''',
    )


def configure(env: RunEnv) -> None:
    with env.site.open("a", encoding="utf-8") as f:
        f.write(f'\n[modules.eessi]\nsite_install = true\nhooks_chain = "{env.root}/chain.py"\n')
    (env.root / "chain.py").write_text("", encoding="utf-8")
    write_exec(env.stubs / "eb", observe(RUN_EB))
    write_exec(env.stubs / "eb-staged-rebuild", observe(RUN_STAGED))


def test_hook_receives_the_requested_recipe_across_all_source_and_build_steps(tmp_path: Path) -> None:
    env = _setup_sources(tmp_path)
    configure(env)
    out = env.go("Main-2.eb --hooks=/site.py\n", {"STUB_EB_MISSING": "Dep-1.eb"})
    assert out.code == 0, out.stderr
    assert env.calls("hook.calls") == [
        "probe Main-2.eb direct",
        "fetch Main-2.eb direct",
        "build Main-2.eb direct",
    ]
    assert "EB_SITE_HOOKS=/site.py" in env.file_text("env.build.Main-2")
    assert "EB_SITE_HOOKS=/site.py" in env.file_text("env.fetch.Dep-1")


@pytest.mark.parametrize("installed,mode", [(True, "staged"), (False, "plain")])
def test_hook_reads_dispatch_decision_on_the_build_node(tmp_path: Path, installed: bool, mode: str) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    configure(env)
    if installed:
        env.install_module("Main/2.lua")
    out = env.go("Main-2.eb --rebuild\n")
    assert out.code == 0, out.stderr
    assert env.calls("hook.calls") == [f"build Main-2.eb {mode}"]


def test_site_without_a_chain_keeps_its_original_environment(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path)
    write_exec(env.stubs / "eb", observe(RUN_EB))
    out = env.go("Main-2.eb\n")
    assert out.code == 0, out.stderr
    assert env.calls("hook.calls") == ["unset unset direct"]


def test_staged_hook_can_join_its_input_observations_to_the_publication_journal(tmp_path: Path) -> None:
    env = RunEnv.create(tmp_path, "[rebuild]\nstaged = true\n")
    configure(env)
    env.install_module("Main/2.lua")
    write_exec(
        env.stubs / "eb-staged-rebuild",
        RUN_STAGED.replace(
            'echo "$*" >> "$D/staged.calls"',
            'echo "$EB_PIPELINE_STAGED_RUN_ID" > "$D/selected.id"\necho "$*" >> "$D/staged.calls"',
        ),
    )
    out = env.go("Main-2.eb --rebuild\n")
    assert out.code == 0, out.stderr
    args = env.calls("staged.calls")[0].split()
    assert env.file_text("selected.id").strip() == args[args.index("--run-id") + 1]

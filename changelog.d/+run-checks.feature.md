`run` gains `--verify-install`, `--check-licences` and `--check-built-sources`:
the checks of `install --verify` and `check` run before anything starts, and a
problem refuses the run with status 78, so one command replaces the three a
driver ran in a shell.

`eb-pipeline status --durations` prints one `step` line for each phase under its target.
Each `step` line carries the phase name, the phase status and the phase duration.
A missing duration is `-`.
An invalid duration is negative, non-finite, non-numeric, or too large for a 64-bit count, and it is shown as `invalid`.
`--lines --durations` ends each unfinished package line with that package's duration, in those same forms.
`--format json --durations` adds `durations` to each listed target.
A missing or invalid `duration_seconds` on a `durations` entry, and on the target, is `null`.
With `--durations`, a phase or a package with no recorded duration leaves `duration_seconds` out.
With `--durations`, a phase or a package with an invalid duration writes `null`.
With `--lines --durations`, each entry of `lines` gains `duration`.
`--durations` with `--compare` exits 2.
Without `--durations`, `status` writes the same bytes and exits with the same status as before.

`eb-pipeline status --lines` prints each package whose status is not success under its target, with the easyconfig, the status and the log.
The run line and the target line stay.
`--format json --lines` keeps one JSON status document and adds those packages as `lines` on each listed target.
`--lines` combines with `--target`, `--last` and `--problems-only`.

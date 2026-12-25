`eb-pipeline status --compare STAMP` compares the package statuses of the newest run with the run named STAMP, and prints each package whose status differs.
The newest run is the newest log stamp under the log root.
`--last`, `--problems-only` and `--lines` leave that run and the named run in place.
The comparison is read-only and writes no result file.
`--format json` prints that comparison as one JSON document.
Omitting `--compare` leaves the `status` listing unchanged.

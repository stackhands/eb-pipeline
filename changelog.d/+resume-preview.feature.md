`eb-pipeline run --dry-run --resume-result FILE` prints a resume preview, one `[resume] UNIT: skip` or `[resume] UNIT: rebuild` line for each unit.
The preview runs `eb-stack stack order --hashes-out` and any configured shard planner.
It starts no source fetch and no build, and it writes no result file, metrics file or summary.
It leaves `eb-stack stack oom` off, and it leaves the admission job id unread.
A preview shard plan goes under `.resume-preview/RUN_ID-resume-preview` in the shard directory.

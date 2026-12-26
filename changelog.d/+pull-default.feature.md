`eb-pipeline run` pulls a shard plan by default.
A run whose plan directory has `schedule.json`, whose units build on one kind of node and whose run id fits a worker name builds through one node agent, as `--pull` does.
That holds for a plan that `--shard-plan` names and for one that the `[shards]` planner of the run writes.
A plan that misses one of the three builds as its units, and the `shard` phase logs the reason.
`--static` builds the units whatever the plan has; `--pull` with `--static` is refused.
`--pull` keeps its refusals.

`run --shard-plan DIR --pull` builds a shard plan through the node agent.
The build step is one allocation in which `run-fill` asks `eb-stack stack fill` what to start and on how many cores.
Each task runs the command the run would start for that line, and the run finalizes each line from the agent's report.
A line another node built is `skipped` with a note.
`run-fill` takes its cores from `SLURM_CPUS_ON_NODE` or the cores it may run on, and its memory from `SLURM_MEM_PER_NODE`, when `--cores` and `--mem-mb` are absent.
A plan with CPU prerequisites is refused.
`--pull` without `--shard-plan` is refused.
A line that no task of `schedule.json` names is refused.
A task of `schedule.json` that names two lines of this run is refused.
An absent core count is at least 1 core and at most 4294967295.
On Linux the cores the process may run on are the bits set in its affinity mask.
A memory size of 0 from the allocation is omitted, and an explicit `--mem-mb 0` is kept.
`--pull` refuses a `--run-id` longer than 64 characters, or one with a character other than a letter, a digit, `.`, `_` and `-`.
The pulled unit reserves the sum of the footprints that are present, and one default footprint for each unit that has none.

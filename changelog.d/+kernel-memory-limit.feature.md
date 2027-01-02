`run-fill` and `--node auto` take the smallest memory limit that applies: what Slurm gave the node, `memory.max` of the cgroup and the groups above it, and the memory of the machine.
A job sized with `--mem-per-gpu`, a container and a plain host get a limit too.

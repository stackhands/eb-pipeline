`scheduler.launch` has no default: with `kind = "slurm"` it is required and its program is an absolute path, such as `/usr/bin/srun`; `check` refuses `srun` found on `PATH`.

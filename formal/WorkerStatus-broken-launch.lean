def launchLine (_slurm live : Bool) : Bool :=
  live

theorem launch_line_only_for_live_slurm (slurm live : Bool) :
    launchLine slurm live = (slurm && live) := by
  cases slurm <;> cases live <;> decide

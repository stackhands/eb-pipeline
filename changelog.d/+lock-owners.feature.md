`exec lock-hook` prints an EasyBuild hook that ties each installation lock to its `eb` process with `flock`.
`exec clear-locks` keeps such a lock while that process runs, on any node and for any user, and removes it once the process has ended. It asks Slurm only about locks that this does not settle.

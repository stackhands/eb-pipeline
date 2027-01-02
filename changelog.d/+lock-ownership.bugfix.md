The lock cleanup keeps installation locks when a scheduler reply is incomplete or a lock changes during the query.
It refuses to remove a nonempty lock directory. With `--require-clear`, a job can stop before building when a lock may still be held (exit 75).

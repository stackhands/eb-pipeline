`record` opens `.summary.lock` without waiting on a FIFO and refuses a lock that is not a regular file.
`openLock` classifies an existing lock with `O_PATH` and does not join a FIFO at that name.

Watch, admission, rotation, install, easyblocks, metrics and repository locks open without waiting on a FIFO.
A lock that is not a regular file is refused.
`collect` opens a reaped staging lock the same way.
`Staging.open` keeps `O_EXCL` and uses that open.

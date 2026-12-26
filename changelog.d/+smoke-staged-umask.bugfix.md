The integration smoke rebuilds `SmokeStamp` with `--umask=077`, `--sticky-bit` and `--read-only-installdir`.
`eb-staged-rebuild` then publishes a staged tree whose access matches the live tree that `eb-local` installed.

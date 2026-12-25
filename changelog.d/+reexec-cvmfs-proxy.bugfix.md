The no-mount re-exec bind-mounts `CVMFS_HTTP_PROXY` into `/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf` when that variable is set.
Otherwise, it bind-mounts `http_proxy` or `HTTP_PROXY`.
A host with none of those variables keeps the client image configuration.
The assignment is single-quoted, because CernVM-FS sources that file with `/bin/sh`.
A newline, a carriage return, or a single quote in the value fails the run.

The no-mount re-exec bind-mounts `CVMFS_HTTP_PROXY` into `/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf` when that variable is set.
Otherwise, it bind-mounts `http_proxy` or `HTTP_PROXY`.
A host with none of those variables keeps the client image configuration.
The assignment is single-quoted, because CernVM-FS sources that file with `/bin/sh`.
The run fails on a newline, a carriage return, a single quote, or a tab.
BashOptionsManager prints the value with an unquoted echo.
That echo drops a leading or trailing space, collapses a repeated space, and turns a tab into a space.
It also expands an asterisk, a question mark, or an opening bracket, so the run fails on those bytes.
One internal space separates CernVM-FS proxy entries and stays allowed.
A rejected proxy value fails the run before the tool download.

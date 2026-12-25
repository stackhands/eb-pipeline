The no-mount re-exec bind-mounts `CVMFS_HTTP_PROXY` into `/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf` when that variable is set.
Otherwise, it bind-mounts `http_proxy` or `HTTP_PROXY`.
A host with none of those variables keeps the client image configuration.
The assignment is single-quoted, because CernVM-FS sources that file with `/bin/sh`.
The run fails on a newline, a carriage return, a single quote, or a tab.
BashOptionsManager prints the value with an unquoted echo.
That echo drops a leading or trailing space, collapses a repeated space, and turns an interior tab into a space.
An asterisk, a question mark, or an opening bracket expands when a name in the config directory matches, so the run fails on those bytes.
A first word that is a dash followed only by n, e, and E is an echo flag.
When that word contains n, echo prints no newline and cvmfs2 -o parse waits.
Echo clears the value when the flag contains no n.
One internal space stays allowed, because that echo keeps a single space.
A rejected proxy value fails the run before the tool download.

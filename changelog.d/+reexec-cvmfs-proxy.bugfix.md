The no-mount re-exec bind-mounts `CVMFS_HTTP_PROXY` into `/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf` when that variable is set.
Otherwise, it bind-mounts `http_proxy` or `HTTP_PROXY`.
A host with none of those variables keeps the client image configuration.
The assignment is single-quoted, because CernVM-FS sources that file with `/bin/sh`.
The run fails on a newline, a carriage return, a NUL byte, a single quote, or a tab.
BashOptionsManager prints the value with an unquoted echo.
That echo drops a leading or trailing space or tab and collapses an interior run of spaces or tabs to one space.
An asterisk, a question mark, or an opening bracket expands when a file name in a parsed config directory matches.
The run fails on those bytes.
A first word that is a dash followed only by n, e, and E is an echo flag.
Echo drops every leading word of that form.
Echo prints the words after the last dropped word.
In the dropped words, e turns backslash escapes on, E turns them off, and the last of those letters wins.
When a dropped word contains n, echo adds no newline after the printed words.
With escapes on, backslash-c ends the output and adds no newline.
When the echoed output contains a newline, cvmfs2 -o parse keeps the first line.
An empty first line leaves the value empty.
When the echoed output has no newline, cvmfs2 -o parse waits.
When no word remains and no dropped word contains n, echo leaves the value empty.
eessi.io.conf stores DIRECT when the value is empty and the client profile is single.
Parsing replaces @fqrn@ with the fully qualified repository name and @org@ with the unqualified repository name.
The run fails on those two templates.
One internal space stays allowed, because that echo keeps a single space.
A rejected proxy value fails the run before the tool download.

The no-mount re-exec refuses a home path that contains a colon.
Apptainer `--home` reads a colon as a source and destination separator.
A path that is not absolute, or that contains a newline, fails the run.
An empty or unset `HOME` uses `/tmp`.

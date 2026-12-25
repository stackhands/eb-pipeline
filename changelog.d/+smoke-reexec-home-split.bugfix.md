The no-mount re-exec refuses a home path that contains a colon.
Apptainer `--home` reads a colon as a source and destination separator.
A relative home path is resolved against the working directory.
A newline or a carriage return in the home path fails the run.
An empty or unset `HOME` uses `/tmp`.

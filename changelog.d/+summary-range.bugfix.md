`status` keeps a `summary.json` whose `exit_code` is outside i32.
A later `run` keeps that file and names the field.
`duration_seconds` must stay inside a finite non-negative 64-bit count.

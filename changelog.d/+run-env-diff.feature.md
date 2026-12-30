`eb-pipeline run --env-diff` adds `env_diff` to the result file that `--result` writes.
`env_diff.site` lists the variables that the `[environment]` table of the site file changed.
`env_diff.phases` lists each phase of the plan whose `env` is not empty, with the variables that phase changed.
A phase entry also lists each command that sets variables over its phase environment.
Each change carries `name`, `before` and `after`, and an unset variable is `null`.
A variable whose value stays the same is left out.
A secret variable keeps its name, writes `null` for both values and sets `withheld` to `true`.
`pass`, `key` and `auth` mark a name only as a whole segment, so `GIT_AUTHOR_NAME` and `SSH_ASKPASS` keep their values.
`SSH_AUTH_SOCK` and `GIT_CONFIG_KEY_0` keep their values too.
A value with an `@` anywhere after `://` is withheld, since libpq keeps `?` and `#` inside a password and SQLAlchemy also keeps `/`.
`--env-diff` without `--result`, or with `--dry-run`, exits 2.
Without `--env-diff`, `run` writes the same bytes and exits with the same status as before.

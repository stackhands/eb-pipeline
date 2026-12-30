`eb-pipeline run` prints `(withheld)` in place of a secret value when `environment.drop` removes an inherited variable.
The warning `dropping the inherited NAME (VALUE)` withholds a value by the rules that `run --env-diff` uses.
Those rules now cover the GitHub token prefixes `ghs_`, `ghu_` and `ghr_` in a value and `mysql_pwd` in a name.
`PWD` and `OLDPWD` keep their values.

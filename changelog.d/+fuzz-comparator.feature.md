`zig build fuzz` runs the fuzz tests of the eb-pipeline parsers in safe optimization.
`-Dfuzz-limit` sets the bound from 1 to 1000000 and defaults to 1000.
`zig build comparator` checks the new Lean 4 theorems against `formal/ComparatorChallenges/`.
The archive fuzz tests check that a gzip of an accepted tar is accepted and that a `.tar.gz` that is not gzip is refused.

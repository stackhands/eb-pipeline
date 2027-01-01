`zig build comparator` discovers its challenges from the JSON files in `formal/ComparatorChallenges/` and builds the two modules of each challenge before checking it.
`formal/comparator_check.zig` no longer keeps fixed lists of challenges and modules, so a new challenge needs no edit there.
`formal/comparator_check.zig` is now an unchanged copy of the checker in zig-common, and `formal/comparator_check.sha256` records its SHA-256.

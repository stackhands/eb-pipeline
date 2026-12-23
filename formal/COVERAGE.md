# Formal coverage

`zig build formal` checks the Lean 4 proofs and the Temporal Logic of Actions models in `formal/`.
Install `elan` so that `lean` is on `PATH`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
`elan` reads that pin from `formal/`.
The first Lean run needs the network to fetch that pin.
Install `java` for the Temporal Logic of Actions model checker.
From the top of the repository, pass the model checker jar with `-Dtla2tools=/path/to/tla2tools.jar`:

```bash
zig build formal -Dtla2tools=/path/to/tla2tools.jar --summary all
```

`formal/SummaryRange.lean` checks `fitI32` and `durationFits` from `zig/summary.zig`.
An exit code is accepted only inside a 32-bit signed integer.
A duration is accepted only when it is finite, non-negative, and below the counted limit of `2^64`.
Lean also shows that a finite duration from zero to below `2^64` is accepted.
Each of the first four broken Lean files changes one bound of that model and keeps the refusal theorem.
`formal/SummaryRange-broken-exit.lean` uses an unsigned 32-bit bound.
Lean rejects that unsigned bound.
`formal/SummaryRange-broken-wide.lean` accepts `9223372036854775808`.
Lean rejects that wider bound.
`formal/SummaryRange-broken-duration.lean` drops the finite test.
Lean rejects that dropped test.
`formal/SummaryRange-broken-negative.lean` drops the sign test.
Lean rejects that dropped sign test.
`formal/SummaryRange-broken-refuse-all.lean` refuses every duration.
Lean rejects that refuse-all file.
`formal/SummaryLink.tla` models `openSummary` in `zig/summary.zig`.
`SymlinkIsNotRead` says a symbolic link at `summary.json` is not read.
`formal/SummaryLink.cfg` sets `FollowLink` to false.
`formal/SummaryLink-broken.cfg` sets `FollowLink` to true, and the model checker reports a violation of `SymlinkIsNotRead`.
`zig build formal` runs Lean 4 inside `formal/`, where `formal/lean-toolchain` pins the compiler.
That step also runs the model checker on `formal/SummaryLink.cfg`.

`formal/StampType.lean` covers `listingKeeps` in `zig/summary.zig`.
`selectedRuns` in `zig/summary.zig` uses that function.
`formal/StampType.tla` models the same decision.
`listDirEntries` in `zig/common.zig` supplies the listing type.
A listed directory stays in the list.
A listed file or symbolic link stays out of the list.
A known listing type is not passed to stat.
An unknown listing type is resolved with stat.
A failed stat drops the name.
`formal/StampType-broken-dir.cfg` drops a listed directory.
`formal/StampType-broken-other.cfg` keeps a listed file or symbolic link.
`formal/StampType-broken-stat.cfg` stats a known listing type.
`formal/StampType-broken-unknown.cfg` skips stat for an unknown listing type.
`formal/StampType-broken-fail.cfg` keeps a name whose stat failed.
`formal/broken/DirStays.lean` drops a listed directory.
`formal/broken/FileLeaves.lean` keeps a listed file.
`formal/broken/LinkLeaves.lean` keeps a listed symbolic link.
`formal/broken/UnknownStat.lean` ignores stat for an unknown listing type.
`formal/broken/StatFails.lean` keeps a name whose stat failed.
Each broken file and each broken config fails its own check.
`zig build formal` runs the good checks and the broken variants.
`formal/LeanInstall.lean` covers the formal step and `addListingLean` in `build.zig`.
`formal/LeanInstall.tla` models the order of the install run and the Lean runs.
`zig build formal` runs `lean --version` in `formal/` before any Lean run.
Each Lean run waits for that install run to exit 0.
The Lean runs stay parallel after the install run exits 0.
`formal/LeanInstall-broken-parallel.cfg` lets a Lean run start before the install run ends.
`formal/LeanInstall-broken-failed.cfg` lets a Lean run start after the install run fails.
`formal/broken/LeanInstallPending.lean` lets a Lean run start before the install run starts.
`formal/broken/LeanInstallRunning.lean` lets a Lean run start while the install run is running.
`formal/broken/LeanInstallFailed.lean` lets a Lean run start after the install run fails.
`formal/broken/LeanInstallOk.lean` blocks a Lean run after the install run exits 0.

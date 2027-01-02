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
Each of the first four broken Lean files changes one bound of that model.
Each of those files keeps the refusal theorem.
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
`formal/CheckOrder.lean` checks `combinedCode` in `zig/stack_checks.zig`.
The order is 130, then 143, then 2, then 1, then 78.
A status outside that list is kept when it is the first such status.
It outranks 75.
An empty list reports 1.
The Lean theorems cover 130, 143, 2, 1 and 78 for any list.
The examples cover the first other status, 75, and the empty list.
Each of those lists has length at most 9.
`formal/CheckOrder.tla` models the same function.
`Which` selects one sequence, and each sequence has length at most 9.
Status values in that model are integers from 0 through 255.
`formal/CheckOrder.cfg` expects 130 for `<<130, 2, 1, 143, 78, 75, 0, 4, 5>>`.
`formal/CheckOrder-usage.cfg` expects 2 for `<<0, 75, 4, 5, 78, 1, 2>>`.
`formal/CheckOrder-ranks.cfg` sets `Sweep` and checks every named sequence in one run.
The named sequences are the signal list, the usage list, `<<1, 143, 2>>`, `<<78, 1, 75>>`, `<<75, 78>>`, `<<0, 75, 0>>`, `<<75, 4, 9>>`, `<<9, 4, 75>>`, `<<>>`, `<<0, 0>>`, `<<255, 75, 0>>`, `<<3, 130, 4>>`, `<<76, 77, 75>>`, `<<78, 2, 143, 130, 1, 75>>`, `<<143>>`, and `<<75>>`.
Those sequences expect 130, 2, 143, 1, 78, 75, 4, 9, 1, 1, 255, 130, 76, 130, 143, and 75.
A single-sequence config leaves `Sweep` false and keeps its own `Expected`.
The sweep config's `Expected` is unused, because each named sequence carries its own status.
`formal/CheckOrder-broken-signal.lean` lets 143 outrank 130.
Lean rejects `sigint_wins` on that file because `decide` proves it false.
`formal/CheckOrder-broken-usage.lean` lets 1 outrank 2.
Lean rejects `usage_before_failure` on that file because `decide` proves it false.
`formal/CheckOrder-broken-term.lean` lets 2 outrank 143.
Lean rejects `term_when_no_interrupt` on that file.
`formal/CheckOrder-broken-failure.lean` lets 78 outrank 1.
Lean rejects `failure_before_refusal` on that file.
`formal/CheckOrder-broken-refusal.lean` lets 4 outrank 78.
Lean rejects `refusal_before_other` on that file.
`formal/CheckOrder-broken-examples.lean` lets 75 outrank 4.
Lean rejects `examples` on that file.
`formal/CheckOrder-broken-signal.cfg` sets `LastSignal`, so a later 143 replaces 130.
The model checker reports that `ResultIsExpected` is violated, and the finished state has `best = 143`.
`formal/CheckOrder-broken-usage.cfg` sets `FailureBeforeUsage`, so 1 stays ahead of a later 2.
The model checker reports that `ResultIsExpected` is violated, and the finished state has `best = 1`.
`zig build formal` runs `formal/CheckOrder.lean` and the six broken Lean files.
That step runs the model checker on `formal/CheckOrder.cfg`, `formal/CheckOrder-ranks.cfg`, `formal/CheckOrder-usage.cfg`, and the two broken configs.
Each model-checker invocation passes `-noGenerateSpecTE`.
The listing-type checks stay in that same step.
`formal/ResultDuration.lean` checks `fromResult` in `zig/metrics.zig`.
The bound is `durationFits` in `zig/summary.zig`.
A duration is accepted only when it is finite, non-negative, and below `2^64`.
The Lean model counts whole seconds.
It accepts the integers 0 and `2^64 - 1`.
It refuses a non-finite value, a negative value, and a value at `2^64`.
Zig also refuses a rounded value at or above that limit.
`formal/ResultDuration.tla` checks seven named durations, not every integer.
The model checker stores integers only through `2^31 - 1`.
Lean stores the counted limit `18446744073709551616`.
The kept sample below that limit is the integer `2^64 - 1`.
The model checker names a zero duration, a one-second duration, that kept duration, a duration at the limit, a duration past the limit, a negative duration, and a non-finite duration.
`SummaryKeeps` says a later summary keeps a duration exactly when `fromResult` keeps it.
`formal/ResultDuration.cfg` keeps that property.
`formal/ResultDuration-broken-limit.lean` accepts a duration at `2^64`.
Lean rejects `duration_refuses_counted_limit` on that file because `decide` proves it false.
`formal/ResultDuration-broken-finite.lean` accepts a non-finite duration.
Lean rejects `duration_refuses_nonfinite` on that file because `decide` proves it false.
`formal/ResultDuration-broken-sign.lean` accepts a negative duration.
Lean rejects `duration_refuses_negative` on that file because `decide` proves it false.
`formal/ResultDuration-broken-limit.cfg` keeps a duration at or above `2^64`.
The model checker reports that `SummaryKeeps` is violated, and the finished state keeps the `limit` sample.
`formal/ResultDuration-broken-finite.cfg` keeps a non-finite duration.
The model checker reports that `SummaryKeeps` is violated, and the finished state keeps the `nonfinite` sample.
`formal/ResultDuration-broken-sign.cfg` keeps a negative duration.
The model checker reports that `SummaryKeeps` is violated, and the finished state keeps the `neg` sample.
`formal/ResultDuration-broken-refuse.lean` refuses every duration.
Lean rejects `accepts_zero` on that file because `decide` proves it false.
`formal/ResultDuration-broken-above.lean` accepts one second above `2^64` and still refuses `2^64`.
Lean rejects `duration_refuses_at_limit` on that file.
`formal/ResultDuration-broken-exact.lean` accepts that same second.
Lean rejects `durationFits_exact` on that file.
`formal/ResultDuration-broken-below.lean` refuses the integer `2^64 - 1` and still accepts 0.
Lean rejects `duration_accepts_zero_and_below_limit` on that file.
`formal/ResultDuration-broken-refuse.cfg` refuses every duration.
The model checker reports that `SummaryKeeps` is violated, and the finished state refuses the `zero` sample.
`zig build formal` runs these duration checks with `-noGenerateSpecTE`.

`formal/LockOpen.lean` checks `openLock` in `zig/common.zig`.
`classifyLock` classifies an existing node with `O_PATH` and `O_NOFOLLOW`, so that open leaves a FIFO peer alone.
`formal/LockOpen-broken-join.lean` joins a FIFO peer during that classification.
Lean rejects `classify_leaves_fifo_peer` on that file because `decide` proves it false.
`record` in `zig/summary.zig` uses that function.
`openLock` forces `O_NONBLOCK`, `O_NOFOLLOW` and `O_CLOEXEC`.
`sys.openat` also sets `O_CLOEXEC` on the descriptor it returns.
An idle FIFO is refused when the open is non-blocking, including when the type check is off, because `ENXIO` becomes `error.NotRegularFile`.
A FIFO whose open returned a descriptor is refused by the type check and does not wait.
A socket is refused with `error.NotRegularFile` even when the type check is off.
A device is refused with `error.NotRegularFile` when the type check is on.
A directory is `error.IsDir`.
A symlink is `error.SymLink` and is not followed.
Any other non-regular lock is refused.
An absent lock and a regular lock are taken when the open creates.
Without create, an absent name is not taken.
`pathOpen` models an `O_PATH` open.
That descriptor is not a taken lock.
`flock` on an `O_PATH` descriptor fails with `EBADF`, so `O_PATH` does not replace the non-blocking lock open.
Replacing a FIFO takes the name.
The contract refuses that name and leaves the FIFO in place.
`formal/LockOpen-broken-wait.lean` lets an idle FIFO wait even when non-blocking is requested.
Lean rejects `fifo_lock_returns` on that file because `decide` proves it false.
`formal/LockOpen-broken-fifo.lean` replaces a FIFO with a taken lock.
Lean rejects `fifo_lock_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-enxio.lean` takes an idle FIFO after a non-blocking open.
Lean rejects `idle_fifo_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-opened.lean` takes a FIFO whose open returned a descriptor.
Lean rejects `opened_fifo_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-opened-wait.lean` lets that FIFO wait.
Lean rejects `opened_fifo_does_not_wait` on that file because `decide` proves it false.
`formal/LockOpen-broken-other.lean` takes another non-regular lock.
Lean rejects `other_lock_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-regular.lean` refuses a regular lock.
Lean rejects `regular_lock_is_taken` on that file because `decide` proves it false.
`formal/LockOpen-broken-absent.lean` refuses an absent lock.
Lean rejects `absent_lock_is_taken` on that file because `decide` proves it false.
`formal/LockOpen-broken-symlink.lean` follows a symlink and takes it.
Lean rejects `symlink_is_not_followed` on that file because `decide` proves it false.
`formal/LockOpen-broken-dir.lean` takes a directory.
Lean rejects `directory_lock_is_dir` on that file because `decide` proves it false.
`formal/LockOpen-broken-socket.lean` takes a socket.
Lean rejects `socket_lock_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-socket-open.lean` takes a socket when the type check is off.
Lean rejects `socket_refused_without_type_check` on that file because `decide` proves it false.
`formal/LockOpen-broken-device.lean` takes a device.
Lean rejects `device_lock_is_refused` on that file because `decide` proves it false.
`formal/LockOpen-broken-path.lean` treats an `O_PATH` descriptor as a taken lock.
Lean rejects `path_open_is_not_a_lock` on that file because `decide` proves it false.
`formal/LockOpen-broken-nocreat.lean` takes an absent name when the open does not create.
Lean rejects `absent_without_creat_is_not_taken` on that file because `decide` proves it false.
`formal/LockOpen-broken-nonblock.lean` leaves `O_NONBLOCK` unset.
Lean rejects `open_lock_forces_nonblock` on that file because `decide` proves it false.
`formal/LockOpen-broken-nofollow.lean` leaves `O_NOFOLLOW` unset.
Lean rejects `open_lock_forces_nofollow` on that file because `decide` proves it false.
`formal/LockOpen-broken-cloexec.lean` leaves `O_CLOEXEC` unset.
Lean rejects `open_lock_forces_cloexec` on that file because `decide` proves it false.
On x86_64 the bits `openLock` adds are 657408.
That word is `O_NONBLOCK` 2048, `O_NOFOLLOW` 131072, and `O_CLOEXEC` 524288.
`O_PATH` is 2097152, and that bit stays clear.
A write-only create has the word 657473.
A read-write create has the word 657474.
A read-write open of an existing lock has the word 657410.
A read-write exclusive create has the word 657602.
`S_IFMT` is 61440.
A FIFO mode of 4480 has type bits 4096.
A regular mode of 33188 has type bits 32768.
`openLock` refuses mode 4480 and takes mode 33188.
Errno 6 is `ENXIO`, and `openLock` treats that errno as a refusal.
Errno 9 is `EBADF`, which is what `flock` returns on an `O_PATH` descriptor.
`formal/LockOpen-broken-numbers.lean` clears the `O_NONBLOCK` bit.
Lean rejects `lock_open_numbers` on that file.
`formal/LockOpen.tla` models `openLock` in `zig/common.zig`.
`FifoLockReturns` says a FIFO lock does not wait.
`OtherLockIsRefused` says a FIFO or other non-regular lock is refused.
`RegularLockIsTaken` says an absent or regular lock is taken.
`IdleFifoIsRefused` says a non-blocking open of an idle FIFO is refused.
`OpenedFifoIsRefused` says a FIFO whose open returned a descriptor is refused.
`OpenedFifoDoesNotWait` says that FIFO does not wait.
`SymlinkIsNotFollowed` says a symlink stays a symlink.
`DirectoryIsDir` says a directory stays a directory.
`SocketIsRefused` says a socket is refused.
`DeviceIsRefused` says a device is refused.
`PathOpenIsNotALock` says an `O_PATH` open is not taken.
`AbsentWithoutCreate` says an absent name is missing when the open does not create.
`NonblockIsForced`, `NofollowIsForced` and `CloexecIsForced` say the open forces those three flags.
`formal/LockOpen.cfg` keeps those lock properties.
It generated 72 initial states, 153 states in all, and 81 distinct states.
The depth of that search is 2.
`formal/LockOpen-enxio.cfg` turns the type check off and still refuses an idle FIFO and a socket.
That search has the same 72 initial states, 153 states, 81 distinct states and depth 2.
`formal/LockOpen-path.cfg` checks an `O_PATH` open and does not take it.
It generated 72 initial states, 153 states in all, and 81 distinct states.
The depth of that search is 2.
`formal/LockOpen-nocreat.cfg` leaves an absent name missing.
It generated 72 initial states, 153 states in all, and 81 distinct states.
The depth of that search is 2.
`formal/LockOpen-broken-wait.cfg` lets an idle FIFO wait.
The model checker reports that `FifoLockReturns` is violated, and the finished state has `kind = "fifo"` and `outcome = "waiting"`.
`formal/LockOpen-broken-other.cfg` takes another non-regular lock.
The model checker reports that `OtherLockIsRefused` is violated, and the finished state has `kind = "other"` and `outcome = "taken"`.
An idle FIFO stays refused in that config.
`formal/LockOpen-broken-regular.cfg` refuses an absent or regular lock.
The model checker reports that `RegularLockIsTaken` is violated, and the finished state has `kind = "absent"` and `outcome = "refused"`.
`formal/LockOpen-broken-symlink.cfg` follows a symlink.
The model checker reports that `SymlinkIsNotFollowed` is violated, and the finished state has `kind = "symlink"` and `outcome = "taken"`.
`formal/LockOpen-broken-nofollow.cfg` leaves `O_NOFOLLOW` unset.
The model checker reports that `NofollowIsForced` is violated, and the finished state has `nofollow = FALSE`.
`formal/LockOpen-broken-nonblock.cfg` leaves `O_NONBLOCK` unset.
The model checker reports that `NonblockIsForced` is violated, and the finished state has `nonblock = FALSE`.
`formal/LockOpen-broken-cloexec.cfg` leaves `O_CLOEXEC` unset.
The model checker reports that `CloexecIsForced` is violated, and the finished state has `cloexec = FALSE`.
`formal/LockOpen-broken-dir.cfg` takes a directory.
The model checker reports that `DirectoryIsDir` is violated, and the finished state has `kind = "dir"` and `outcome = "taken"`.
`formal/LockOpen-broken-socket.cfg` takes a socket.
The model checker reports that `SocketIsRefused` is violated, and the finished state has `kind = "socket"` and `outcome = "taken"`.
`formal/LockOpen-broken-device.cfg` takes a device.
The model checker reports that `DeviceIsRefused` is violated, and the finished state has `kind = "device"` and `outcome = "taken"`.
`formal/LockOpen-broken-opened.cfg` takes a FIFO whose open returned a descriptor.
The model checker reports that `OpenedFifoIsRefused` is violated, and the finished state has `kind = "openedFifo"` and `outcome = "taken"`.
`formal/LockOpen-broken-opened-wait.cfg` lets that FIFO wait.
The model checker reports that `OpenedFifoDoesNotWait` is violated, and the finished state has `kind = "openedFifo"` and `outcome = "waiting"`.
`formal/LockOpen-broken-replace.cfg` replaces an idle FIFO.
The model checker reports that `IdleFifoIsRefused` is violated, and the finished state has `kind = "fifo"` and `outcome = "taken"`.
`formal/LockOpen-broken-path.cfg` treats an `O_PATH` open as a taken lock.
The model checker reports that `PathOpenIsNotALock` is violated, and the finished state has `outcome = "taken"`.
`formal/LockOpen-broken-nocreat.cfg` creates an absent name when create is off.
The model checker reports that `AbsentWithoutCreate` is violated, and the finished state has `kind = "absent"` and `outcome = "taken"`.
`FifoPeerStays` says a FIFO peer stays alone.
`formal/LockOpen-broken-join.cfg` joins a FIFO peer.
The model checker reports that `FifoPeerStays` is violated.
`zig build formal` runs these lock checks with `-noGenerateSpecTE`.

`hold`, `saveLocked` and `lockWatchState` in `zig/watch.zig` use `openLock`.
`admissionLock` and `holdRotateLock` in `zig/run.zig`, `lock` in `zig/install.zig`, `apply` in `zig/easyblocks_pins.zig`, `MetricsGuard.init` in `zig/eb_cvmfs.zig` and `commitPinsStepInner` in `zig/exec.zig` use `openLock`.
`collect` in `zig/staging.zig` opens a reaped staging lock with `openLock`.
`Staging.open` creates its lock through `openLock` and keeps `O_EXCL`, so an existing name returns errno 17 without being opened.

## Run pull

`formal/RunPull.lean` covers `pullUnit` in `zig/eb_pipeline.zig`, `unreportedPull` in `zig/run.zig`, `admittedFootprint` in `zig/plan.zig`, and `workerName`, `maskCores`, `affinityCores`, `allocationCores` and `allocationMem` in `zig/fill.zig`.
`formal/RunPull.tla` is the Temporal Logic of Actions model of those functions.
`pull_without_shard_plan_is_refused` states that `--pull` without `--shard-plan` is refused for either value of the role flag.
`cpu_prerequisites_are_refused` states that a shard plan whose units do not share one role is refused.
`one_kind_of_node_is_pulled` states that a shard plan of one kind of node is pulled.
`without_pull_units_stay` states that `cmdRun` hands a run without `--pull` its units for every plan and every role flag; `defaultPull` decides after that, as the section on the default says.
`reported_line_is_finalized` states that a reported line is finalized for either agent exit.
`unreported_line_of_a_clean_agent_is_elsewhere` states that an unreported line of an agent that exits 0 is elsewhere.
`unreported_line_of_a_failed_agent_names_the_agent` states that an unreported line of a failed agent names the agent.
`given_cores_are_kept` states that given cores win over `SLURM_CPUS_ON_NODE`.
`slurm_cores_fill_absent_cores` states that a positive `SLURM_CPUS_ON_NODE` fills absent cores, and that a zero count does not.
`slurm_memory_fills_absent_memory` states that a positive limit, such as the one from `SLURM_MEM_PER_NODE`, fills absent memory, and that a zero count does not.
`given_memory_is_kept` states that given memory wins over a limit.
`absent_cores_are_at_least_one` states that a missing core count, including a `SLURM_CPUS_ON_NODE` of 0, is at least 1.
`absent_cores_fit_u32` states that the same count is at most 4294967295.
That bound is `2^32 - 1`, the largest core count `allocationCores` in `zig/fill.zig` passes on.
`given_zero_memory_is_kept` states that an explicit memory of 0 stays 0.
`rewritten_run_id_is_refused` states that `workerName` rewrites `+`, `:` and `@` to `_`, cuts a 65-character id to 64, and that `--pull` refuses those ids.
`workerName("pr-1234.rome+gpu")`, `workerName("pr-1234.rome:gpu")` and `workerName("pr-1234.rome@gpu")` are `pr-1234.rome_gpu`.
`workerName` of 65 `a` characters is 64 `a` characters, and `--pull` refuses that 65-character id.
`workerName("run/7-cpu")` is `run_7-cpu`, and `workerName("/x")` is `n_x`.
`pulled_footprint_is_the_sum` states that a pulled unit admits the saturating sum of the footprints that are present, plus `default_footprint` for each missing one.
Footprints 111 and 222 admit 333 when `default_footprint` is 10.
A footprint of 111 and a missing footprint admit 121.
Two missing footprints admit 20.
A unit with no footprint and a missing count of 0 admits one `default_footprint`.
The sum of `2^64 - 1` and 1 stays `2^64 - 1`.
`full_affinity_mask_is_counted` states that `maskCores` sums the set bits of sixteen 64-bit words.
Sixteen words of 64 set bits count as 1024, and clearing one bit counts as 1023.
A failed affinity read counts as 1.
A two-bit word counts as 2.
Each of those theorems has a broken Lean file `formal/RunPull-broken-*.lean`.
Lean rejects each broken file because `decide` proves the theorem false.
`formal/RunPull-broken-floor.lean` drops the floor of 1.
`formal/RunPull-broken-limit.lean` drops the bound of 4294967295.
`formal/RunPull-broken-zero-mem.lean` replaces an explicit 0 with a positive `SLURM_MEM_PER_NODE`.
On Lean 4.34.1, `decide` alone rejects a theorem that names a free variable.
Those theorems use `decide +revert`, which is still the kernel decision procedure.
`formal/RunPull.tla` extends `Integers`, `Sequences` and `FiniteSets`.
`Integers` defines the comparisons on the core and memory counts.
`Sequences` defines the worker-name characters.
`FiniteSets` defines the count of affinity bits.
A run id in that model is a sequence of characters, because the model checker does not apply a string as a function.
`PullNeedsShardPlan` requires `--pull` without `--shard-plan` to be refused.
`CpuPrerequisitesRefused` requires a plan with CPU prerequisites to be refused.
`OneKindOfNodeIsPulled` requires a plan of one kind of node to be pulled.
`WithoutPullUnitsStay` requires `cmdRun` to hand a run without `--pull` its units.
`ReportedLineIsFinalized` requires a reported line to be finalized.
`UnreportedCleanAgentIsElsewhere` requires an unreported line of a clean agent to be elsewhere.
`UnreportedFailedAgentNamesAgent` requires an unreported line of a failed agent to name the agent.
`GivenCoresAreKept` requires given cores to be kept.
`SlurmCoresFillAbsentCores` requires a positive Slurm core count to fill absent cores.
`SlurmMemoryFillsAbsentMemory` requires a positive Slurm memory to fill absent memory.
`GivenMemoryIsKept` requires given memory to be kept.
`AbsentCoresAtLeastOne` requires a finished allocation with no given cores and no positive Slurm cores to state at least 1 core.
`AbsentCoresFitLimit` requires that same allocation to state at most `CoreLimit`.
`CoreLimit` is 8, a stand-in for 4294967295, because the model checker stores integers only through `2^31 - 1`.
`seenCores` is 0, 4 or 9, so the model has a seen count below and above that limit.
`ExplicitZeroMemoryIsKept` requires an explicit memory of 0 to stay 0.
`RewrittenRunIdIsRefused` requires `workerName` to rewrite `pr-1234.rome+gpu`, `pr-1234.rome:gpu` and `pr-1234.rome@gpu` to `pr-1234.rome_gpu`, to cut 65 `a` characters to 64, and to refuse those ids under `--pull`.
It also requires `run/7-cpu` to become `run_7-cpu` and `/x` to become `n_x`.
`PulledFootprintIsTheSum` requires the admissions 333, 121 and 20, and the sums of the pairs drawn from 1, 2 and 3.
A unit with no footprint and a missing count of 0 admits the default of 10.
`FullAffinityMaskIsCounted` requires the set of bit indices `0..1023` to count as 1024 and that set without `0` to count as 1023.
A failed affinity read counts as 1, and a set of two bits counts as 2.
The model checker cannot store a 64-bit word, because its integers stop at `2^31 - 1`.
Lean sums the popcounts of the sixteen words.
`hasGivenMem` separates an explicit memory from an absent one, and an absent memory is -1.
The good config sets every broken constant false.
`formal/RunPull.cfg` generated 3072 initial states, 9216 states in all, and 6144 distinct states, at depth 2.
Each `formal/RunPull-broken-*.cfg` sets one broken constant true, and the model checker reports a violation of the matching invariant.
`formal/RunPull-broken-needs-plan.cfg` sets `PullWithoutPlan`, so `--pull` without `--shard-plan` becomes the agent.
`formal/RunPull-broken-plain.cfg` sets `DropUnits`, so `cmdRun` turns a run without `--pull` into the agent.
`formal/RunPull-broken-cpu.cfg` sets `PullMixed`, so a plan with CPU prerequisites becomes the agent.
`formal/RunPull-broken-agent.cfg` sets `KeepUnits`, so a plan of one kind of node stays as separate units.
`formal/RunPull-broken-reported.cfg` sets `SkipReported`, so a reported line is elsewhere.
`formal/RunPull-broken-elsewhere.cfg` sets `FinalizeUnreported`, so an unreported line of a clean agent is finalized.
`formal/RunPull-broken-failed.cfg` sets `ElsewhereOnFailure`, so an unreported line of a failed agent is elsewhere.
`formal/RunPull-broken-cores.cfg` sets `SlurmOverridesCores`, so a Slurm core count replaces given cores.
`formal/RunPull-broken-slurm-cores.cfg` sets `IgnoreSlurmCores`, so absent cores ignore a positive Slurm count.
`formal/RunPull-broken-slurm-mem.cfg` sets `IgnoreSlurmMem`, so absent memory ignores a positive Slurm count.
`formal/RunPull-broken-mem.cfg` sets `SlurmOverridesMem`, so a Slurm memory replaces given memory.
`formal/RunPull-broken-floor.cfg` sets `ZeroAbsentCores`, so absent cores with no positive Slurm count become 0.
`formal/RunPull-broken-limit.cfg` sets `UnboundSeen`, so a seen count of 9 stays 9.
`formal/RunPull-broken-zero-mem.cfg` sets `SlurmOverridesZeroMem`, so a positive Slurm memory replaces an explicit memory of 0.
`formal/RunPull-broken-worker.cfg` sets `AcceptRewrittenId`, so `--pull` starts an agent for `pr-1234.rome+gpu` and for a 65-character id.
`formal/RunPull-broken-footprint.cfg` sets `MaxFootprint`, so footprints 111 and 222 admit 222, and two missing footprints admit one default.
`formal/RunPull-broken-mask.cfg` sets `OverflowMask`, so a count of 1024 becomes 0 and a count of 1023 stays 1023.
`formal/ResumePreview.lean` covers `previewWord` in `zig/resume.zig`, `Scope.logDir` in `zig/resolve.zig`, `Planner.shardDir` in `zig/plan.zig`, the resume preview branch of `run` in `zig/run.zig`, and the resume gate of `cmdRunInner` in `zig/eb_pipeline.zig`.
`dry_with_resume_is_preview` says `--dry-run` with `--resume-result` is a resume preview.
`dry_without_resume_is_fresh` says `--dry-run` alone stays a fresh dry run.
`preview_evaluates_prior` says a resume preview reads the prior result.
`preview_starts_no_build` says a resume preview starts no build.
`skipped_unit_is_skip` and `rebuilt_unit_is_rebuild` say the preview names a skipped unit `skip` and a rebuilt unit `rebuild`.
`preview_log_stamp_is_separate` says the preview log stamp ends in `-resume-preview`.
`live_log_stamp_stays` says a live run keeps its log stamp.
`formal/ResumePreview-broken-mode.lean` makes the pair of flags a fresh dry run, and Lean rejects `dry_with_resume_is_preview` because `rfl` fails.
`formal/ResumePreview-broken-fresh.lean` makes a dry run without a resume file a preview, and Lean rejects `dry_without_resume_is_fresh`.
`formal/ResumePreview-broken-prior.lean` skips the prior result, and Lean rejects `preview_evaluates_prior`.
`formal/ResumePreview-broken-build.lean` starts a build from a preview, and Lean rejects `preview_starts_no_build`.
`formal/ResumePreview-broken-skip.lean` names a skipped unit `rebuild`, and Lean rejects `skipped_unit_is_skip`.
`formal/ResumePreview-broken-rebuild.lean` names a rebuilt unit `skip`, and Lean rejects `rebuilt_unit_is_rebuild`.
`formal/ResumePreview-broken-stamp.lean` keeps the plain log stamp for a preview, and Lean rejects `preview_log_stamp_is_separate`.
`formal/ResumePreview-broken-live-stamp.lean` adds `-resume-preview` to a live stamp, and Lean rejects `live_log_stamp_stays`.
`Scope.logDir` trims trailing slashes, then joins `<root>/<stamp>/<target>` or `<root>/<stamp>-resume-preview/<target>`.
`scope_log_dir_preview` and `scope_log_dir_live` use the trimmed root from the Zig test, `/opt/logs`, the stamp `20260101_000000`, and the target `cpu`.
`Planner.shardDir` trims trailing slashes, then joins `<base>/<run-id>` for a live run and `<base>/.resume-preview/<run-id>-resume-preview` for a resume preview.
`preview_shard_dir_avoids_suffixed_run_id` says the preview path string of `r1` differs from the live path string of `r1-resume-preview`.
The Lean 4 check and the Temporal Logic of Actions check compare those path strings.
A symbolic link at `.resume-preview` is outside those checks.
`formal/ResumePreview-broken-suffixed-run.lean` puts the preview beside the live run directories, and Lean rejects that theorem because `decide` proves it false.
`preview_starts_no_oom` says a requested out-of-memory preflight stays off during a resume preview.
`preview_requires_no_job_id` says a resume preview leaves the admission job id unread.
`formal/ResumePreview-broken-oom.lean` starts the out-of-memory preflight from a preview, and Lean rejects `preview_starts_no_oom`.
`formal/ResumePreview-broken-job.lean` requires the admission job id from a preview, and Lean rejects `preview_requires_no_job_id`.
`two_units_partition` says one skipped unit and one rebuilt unit are 1 and 1, and those two counts add to 2.
`formal/ResumePreview-broken-count.lean` says the two counts add to 3, and Lean rejects `two_units_partition`.
`shard_dir_preview` and `shard_dir_live` use the trimmed base `/scratch/shards` and the run id `r1`.
`formal/ResumePreview-broken-scope-preview.lean` drops the preview suffix, and Lean rejects `scope_log_dir_preview` because `rfl` fails.
`formal/ResumePreview-broken-scope-live.lean` adds that suffix to a live directory, and Lean rejects `scope_log_dir_live`.
`formal/ResumePreview-broken-shard-preview.lean` drops the shard suffix, and Lean rejects `shard_dir_preview`.
`formal/ResumePreview-broken-shard-live.lean` adds that suffix to a live shard directory, and Lean rejects `shard_dir_live`.
`outcome` is the resume gate in `cmdRunInner` followed by the preview branch of `run`.
`codeNat` maps an accepted finish to 0, a usage failure to 2, and an identity refusal to 78.
`exit_codes` states those three numbers.
`formal/ResumePreview-broken-exit-codes.lean` maps the refusal to 1, and Lean rejects `exit_codes` because `decide` proves it false.
A preview fetches no sources and starts no build, for every enabled flag, identity, skip bit, shard planner, output option, attestation setting, and rotate-lock setting.
`preview_never_fetches` and `preview_never_builds` state those two facts.
`formal/ResumePreview-broken-no-fetch.lean` fetches sources from a matching preview, and Lean rejects `preview_never_fetches`.
`formal/ResumePreview-broken-no-build.lean` starts a build from that preview, and Lean rejects `preview_never_builds`.
A preview writes no result file, no metrics file, and no `--summary` file, including when those options are set.
`preview_writes_no_result_metrics_or_summary` states that.
`formal/ResumePreview-broken-no-write.lean` writes the result from a matching preview, and Lean rejects that theorem.
`writesRunSummary` is `summary.json` from `writeSummary` in `zig/eb_pipeline.zig`.
That write runs only when the run is not a dry run, so a preview leaves it false.
`preview_writes_no_run_summary` states that.
`formal/ResumePreview-broken-run-summary.lean` records that file from a matching preview, and Lean rejects `preview_writes_no_run_summary`.
A preview with `[resume] enabled` false exits 2 before it reads the prior result, runs the identity command, or prints a resume line.
The version check still runs, because `cmdRunInner` calls it before that gate.
`preview_disabled_exits_2` states that exit.
`formal/ResumePreview-broken-enabled.lean` accepts the disabled preview, and Lean rejects `preview_disabled_exits_2`.
A preview whose input digest differs exits 78 after the identity command.
It prints no resume line, runs no shard planner, fetches nothing, builds nothing, and writes none of the three files.
Its log and shard directories still use the preview suffix, and it takes neither the attestation step nor the rotation lock.
`preview_mismatch_exits_78` states that refusal.
`formal/ResumePreview-broken-digest.lean` accepts the mismatched preview, and Lean rejects `preview_mismatch_exits_78`.
A matching preview prints `skip` or `rebuild`, runs the identity command, and runs a shard planner only when one is configured.
`preview_match_prints_skip` and `preview_match_prints_rebuild` state the two words.
`formal/ResumePreview-broken-word-skip.lean` prints `rebuild` for a skipped unit, and Lean rejects `preview_match_prints_skip`.
`formal/ResumePreview-broken-word-rebuild.lean` prints `skip` for a rebuilt unit, and Lean rejects `preview_match_prints_rebuild`.
`preview_checks_versions` says every preview request runs the version check.
`formal/ResumePreview-broken-versions.lean` skips that check on a matching preview, and Lean rejects `preview_checks_versions`.
`preview_skips_attest_and_rotate` says a preview takes neither step.
`formal/ResumePreview-broken-attest.lean` attests a matching preview, and Lean rejects `preview_skips_attest_and_rotate`.
A fresh dry run reads no prior result, runs no identity command, runs no shard planner, fetches nothing, builds nothing, writes nothing, and skips the version check.
`fresh_dry_starts_nothing` states that.
`formal/ResumePreview-broken-fresh-run.lean` runs the identity command from a fresh dry run, and Lean rejects `fresh_dry_starts_nothing`.
A live resume whose digest differs exits 78 with no fetch and no build.
The result file and the metrics file still follow those options, and `--summary` appends only when that option names a file.
`live_mismatch_exits_78` states that refusal.
`formal/ResumePreview-broken-live-digest.lean` accepts the mismatched live resume, and Lean rejects `live_mismatch_exits_78`.
A matching live resume fetches sources and builds.
It writes the result file, the metrics file, and the `--summary` file only when those options name a path.
`live_match_fetches_and_builds` states that.
`formal/ResumePreview-broken-live-build.lean` finishes a matching live resume without a build, and Lean rejects `live_match_fetches_and_builds`.
`live_records_run_summary` says an enabled live resume records `summary.json` in the run directory, including after a changed digest.
`formal/ResumePreview-broken-live-summary.lean` skips that file on a matching live resume, and Lean rejects `live_records_run_summary`.
`plain_live_records_run_summary` says a run that is not a dry run and not a resume records the same file.
`formal/ResumePreview-broken-plain-summary.lean` skips that file, and Lean rejects `plain_live_records_run_summary`.
`formal/ResumePreview.tla` models the same gate and the same branch of `run`.
`freshDry` is `--dry-run` without `--resume-result`.
`preview` is `--dry-run` with `--resume-result` while `[resume] enabled` is true.
`live` is `--resume-result` without `--dry-run` while `[resume] enabled` is true.
`blocked` is `--resume-result` while `[resume] enabled` is false.
`writeBlock` is the write of the result, metrics and summary in `cmdRunInner`.
`writeSummary` records `summary.json` in the run directory inside that write.
The result file, the metrics file, and the `--summary` file follow their options.
A preview keeps `writeBlock` false.
A live resume sets it, including after an identity mismatch.
`PreviewStartsNoBuild` says a resume preview starts no build.
`PreviewRunsIdentity` says a resume preview that has left the open step has run the identity command.
`PreviewLogIsSeparate` says a resume preview uses the preview log directory.
`LiveLogStays` says a fresh dry run and a live resume keep the run log directory.
`FreshDryStartsNothing` says a fresh dry run reads no prior result, runs no identity command, fetches nothing, builds nothing, prints no resume line, and leaves `writeBlock` false.
`PreviewStartsNoFetch` says a resume preview fetches no sources.
`PreviewWritesNothing` says a resume preview leaves `writeBlock` false.
`PreviewShardIsSeparate` says a resume preview uses the preview shard directory.
`LiveShardStays` says a fresh dry run and a live resume keep the run shard directory.
`MismatchStops` says a changed identity finishes at exit 78, with no shard planner, no fetch, no build, and no resume line.
A live resume in that state has `writeBlock` true, and a preview has it false.
`PreviewMatchPrints` says a matching preview prints the resume lines.
`PreviewMatchRunsPlanner` says a matching preview runs a configured shard planner before those lines.
`ResumeDisabledStops` says a disabled resume stays at the usage exit, reads no prior result, and leaves the identity command, the build, and `writeBlock` alone.
`ResumeReadsPrior` says a preview and a live resume have read the prior result once they leave the start step.
`formal/ResumePreview.cfg` sets every mutant constant to false.
The model checker finds 10 initial states, 53 generated states, and 43 distinct states.
The depth of that search is 6.
`formal/ResumePreview-broken-build.cfg` lets a preview build.
The model checker reports that `PreviewStartsNoBuild` is violated, and the finished state has `mode = "preview"` and `built = TRUE`.
`formal/ResumePreview-broken-identity.cfg` skips the identity command.
The model checker reports that `PreviewRunsIdentity` is violated, and the finished state has `phase = "identified"` and `identity = FALSE`.
`formal/ResumePreview-broken-log.cfg` puts a preview in the run log directory.
The model checker reports that `PreviewLogIsSeparate` is violated, and the finished state has `logDir = "run"`.
`formal/ResumePreview-broken-live-log.cfg` puts a fresh dry run in the preview log directory.
The model checker reports that `LiveLogStays` is violated, and the finished state has `mode = "freshDry"` and `logDir = "preview"`.
`formal/ResumePreview-broken-fresh.cfg` sends a fresh dry run into sources.
The model checker reports that `FreshDryStartsNothing` is violated, and the finished state has `phase = "sources"` and `fetched = TRUE`.
`formal/ResumePreview-broken-fetch.cfg` records a source fetch on a preview.
The model checker reports that `PreviewStartsNoFetch` is violated, and the finished state has `fetched = TRUE` and `built = FALSE`.
`formal/ResumePreview-broken-write.cfg` enters the write from a preview.
The model checker reports that `PreviewWritesNothing` is violated, and the finished state has `writeBlock = TRUE` and `built = FALSE`.
`formal/ResumePreview-broken-shard.cfg` puts a preview in the run shard directory.
The model checker reports that `PreviewShardIsSeparate` is violated, and the finished state has `shardDir = "r1"`.
`formal/ResumePreview-broken-live-shard.cfg` puts a fresh dry run in the preview shard directory.
The model checker reports that `LiveShardStays` is violated, and the finished state has `mode = "freshDry"` and `shardDir = ".resume-preview/r1-resume-preview"`.
`PreviewShardAvoidsSuffixedRun` says a resume preview path string differs from the live path string of the run id that ends in `-resume-preview`.
`PreviewStartsNoOom` says a resume preview leaves the out-of-memory preflight off.
`PreviewSkipsJobGate` says a resume preview leaves the admission job id unread.
`formal/ResumePreview-broken-collide.cfg` puts a preview shard plan beside the live run directories.
The model checker reports that `PreviewShardAvoidsSuffixedRun` is violated.
`formal/ResumePreview-broken-oom.cfg` starts the out-of-memory preflight from a preview.
The model checker reports that `PreviewStartsNoOom` is violated.
`formal/ResumePreview-broken-job.cfg` requires the admission job id from a preview.
The model checker reports that `PreviewSkipsJobGate` is violated.
`formal/ResumePreviewCount.tla` models the resume preview line loop in `run` in `zig/run.zig` and `previewWord` in `zig/resume.zig`.
`LinesMatchUnits` says the skip count plus the rebuild count equals the number of print actions.
A newline inside a unit name is outside that model.
`FinishedAgrees` says a finished preview's counts equal the number of units of each word.
`formal/ResumePreviewCount.cfg` sets `DoubleSkip` and `LieAboutSkip` to false.
The model checker finds 4 initial states, 16 generated states and 12 distinct states.
The depth of that search is 3.
`formal/ResumePreviewCount-broken-sum.cfg` sets `DoubleSkip` to true.
The model checker reports that `LinesMatchUnits` is violated.
`formal/ResumePreviewCount-broken-agree.cfg` sets `LieAboutSkip` to true.
The model checker reports that `FinishedAgrees` is violated.
`formal/ResumePreview-broken-mismatch.cfg` keeps planning after a changed identity.
The model checker reports that `MismatchStops` is violated, and the finished state has `phase = "planned"` and `identityMatch = FALSE`.
`formal/ResumePreview-broken-words.cfg` finishes a matching preview without the resume lines.
The model checker reports that `PreviewMatchPrints` is violated, and the finished state has `phase = "done"` and `words = FALSE`.
`formal/ResumePreview-broken-planner.cfg` skips a configured shard planner.
The model checker reports that `PreviewMatchRunsPlanner` is violated, and the finished state has `planner = TRUE` and `shard = FALSE`.
`formal/ResumePreview-broken-blocked.cfg` continues a disabled resume.
The model checker reports that `ResumeDisabledStops` is violated, and the finished state has `mode = "blocked"`, `phase = "done"`, and `exit = "ok"`.
`formal/ResumePreview-broken-prior.cfg` opens a preview without the prior result.
The model checker reports that `ResumeReadsPrior` is violated, and the finished state has `phase = "opened"` and `prior = FALSE`.
Each model-checker invocation passes `-noGenerateSpecTE`.
`zig build formal -Dtla2tools=/path/to/tla2tools.jar --summary all` runs these checks.
## Run pull by default

`formal/RunDefaultPull.lean` covers `defaultPull` in `zig/run.zig` and the options `pull_units` and `default_pull_dir` that `cmdRun` in `zig/eb_pipeline.zig` sets.
The model has five inputs: `--static`, whether the run has a shard plan, whether the run id is a worker name, whether the plan directory has `schedule.json`, and whether the units have more than one role.
`static_units_stay` states that `--static` keeps the units for every other input.
`unsharded_units_stay` states that a run with no shard plan keeps its units.
`a_schedule_is_pulled_by_default` states that a sharded run with a worker name, a `schedule.json` and one role becomes the agent.
`the_default_never_refuses` states that no input is refused: a plan that cannot be pulled builds as its units.
`the_default_pulls_only_a_plan_it_can` states that the agent is chosen for that one combination of inputs and no other.
`formal/RunDefaultPull-broken-static.lean` leaves `--static` out of the decision, and Lean rejects `static_units_stay`.
The Temporal Logic of Actions model of `formal/RunPull.tla` covers the `--pull` flag and does not model this default.

## Slurm worker status

`formal/WorkerStatus.lean` covers `wraps`, `Watch.poll` and `Watch.reminderDue` in `zig/worker_status.zig`, and `Scope.launchRouted` in `zig/resolve.zig`.
The Lean definition `launchLine` models `wraps`.
`launch_line_only_for_live_slurm` says a launch line is printed only for a live Slurm launch.
`reminder_repeats_a_queued_allocation` says a queued allocation that has waited and is due is reminded.
`reminder_waits_fifteen_minutes` says a queued allocation that has not waited out the interval is not reminded.
`started_worker_ends_reminders` says a started worker is not reminded.
`unqueued_allocation_has_no_reminder` says an allocation that was not queued has no reminder.
`queued_allocation_is_reported` says a queued Slurm allocation is reported.
`started_worker_is_reported` says a started Slurm worker is reported.
`local_run_keeps_its_console` says a local run prints none of these lines.
`nsPerMin` is `60000000000`, and `remindEvery` is `15 * nsPerMin`, the same interval as `remind_every` in `zig/worker_status.zig`.
`reminder_interval_is_fifteen_minutes` says that product is the interval.
`first_reminder_reports_fifteen_minutes` says a clock at `1 + remindEvery`, with the queue marked at `1`, reports 15 minutes.
`reminder_is_quiet_before_fifteen_minutes` says one nanosecond earlier reports nothing.
`second_reminder_reports_thirty_minutes` says `1 + 2 * remindEvery` reports 30 minutes, and `2 + remindEvery` reports nothing while the next reminder is still `1 + 2 * remindEvery`.
`pollReminder` reads a start line before it asks whether a reminder is due, which is the order in `Watch.poll`.
`scan_before_reminder` says a due queue prints no reminder when that read sees a start.
`queued_reminder_survives_a_scan_without_a_start` says the same due queue still reports 15 minutes when the read does not see a start.
Each of those theorems has a broken Lean file `formal/WorkerStatus-broken-*.lean`.
Lean rejects each broken file because `decide` proves the theorem false.
`formal/WorkerStatus.tla` models the same functions.
The model checker counts whole minutes on the monotonic clock, and each tick advances one minute.
`LaunchLineOnlyForLiveSlurm` requires the launch line only for a live Slurm launch.
`ReminderRepeatsQueuedAllocation` requires a queued allocation to be reminded once `now` reaches `queuedAt + 15`.
`ReminderWaitsFifteenMinutes` requires no reminder while `now` is still below that mark.
`StartedWorkerEndsReminders` requires the reminder count to stay put once a worker has started.
`UnqueuedAllocationHasNoReminder` requires no reminder before a queue is seen.
`QueuedAllocationIsReported` requires a queued Slurm allocation to be reported.
`StartedWorkerIsReported` requires a started Slurm worker to be reported.
`LocalRunKeepsItsConsole` requires a local run to keep its console.
`ScanBeforeReminder` requires the step that first sees a started worker to leave the reminder count unchanged.
`formal/WorkerStatus.cfg` keeps those properties.
The model checker finds 4 initial states, 7004 states in all, and 4768 distinct states.
The depth of that search is 34.
`formal/WorkerStatus-broken-launch.cfg` prints a launch line for a live run that is not Slurm.
The model checker reports that `LaunchLineOnlyForLiveSlurm` is violated, and the finished state has `slurm = FALSE`, `live = TRUE` and `launch = "shown"`.
`formal/WorkerStatus-broken-repeat.cfg` never reminds.
The model checker reports that `ReminderRepeatsQueuedAllocation` is violated, and the finished state has `seen = "queued"`, `now = 15` and `reminded = 0`.
`formal/WorkerStatus-broken-early.cfg` reminds a queued allocation before 15 minutes.
The model checker reports that `ReminderWaitsFifteenMinutes` is violated, and the finished state has `seen = "queued"`, `now = 1` and `reminded = 1`.
`formal/WorkerStatus-broken-started.cfg` reminds a worker that has already started.
The model checker reports that `StartedWorkerEndsReminders` is violated, and the finished state has `seen = "started"` and `reminded = 1`.
`formal/WorkerStatus-broken-unqueued.cfg` reminds before a queue is seen.
The model checker reports that `UnqueuedAllocationHasNoReminder` is violated, and the finished state has `seen = "none"` and `reminded = 1`.
`formal/WorkerStatus-broken-queued.cfg` hides a queued allocation.
The model checker reports that `QueuedAllocationIsReported` is violated, and the finished state has `slurm = TRUE`, `seen = "queued"` and `console = "silent"`.
`formal/WorkerStatus-broken-worker.cfg` hides a started worker.
The model checker reports that `StartedWorkerIsReported` is violated, and the finished state has `slurm = TRUE`, `seen = "started"` and `console = "silent"`.
`formal/WorkerStatus-broken-local.cfg` copies a worker line onto a local run.
The model checker reports that `LocalRunKeepsItsConsole` is violated, and the finished state has `slurm = FALSE` and `console = "queued"`.
`formal/WorkerStatus-broken-scan.cfg` counts a reminder on the step that first sees a started worker.
The model checker reports that `ScanBeforeReminder` is violated, and the finished state has `seen = "started"` and `reminded = 1`.
`StartedWorkerEndsReminders` and `ScanBeforeReminder` are action properties, and the model checker exits 13 when either is violated.
Each broken invariant exits 12.
`formal/WorkerLines.lean` covers `jobId`, `stepId`, `parse`, `wraps` and `Watch.reminderDue` in `zig/worker_status.zig`, and the reminder decision in `Watch.poll`.
`reminder_minutes_follow_the_monotonic_clock` states that the interval is 15 times 60 times 1000000000 nanoseconds.
That theorem also states that the first reminder reports 15 minutes and the second reports 30.
A queued allocation reports nothing at `remindEvery` while the next reminder is `1 + remindEvery`.
A started worker reports nothing, and so does an allocation that was not queued.
`parse_keeps_the_worker_and_drops_the_anchor` accepts job `104`, step `0`, and the step words `batch`, `extern`, `interactive` and `-`.
It rejects a leading zero, an empty id, a 21-digit id, a trailing extra field, and the anchor sentence.
`wraps_is_the_live_slurm_handshake` accepts `__worker-status` only when `--` is the next argument.
`started_line_suppresses_a_due_reminder` states that a start line already in the log suppresses a due reminder, and a quiet log does not.
`formal/WorkerLines-broken-clock.lean` uses a 14-minute interval.
`formal/WorkerLines-broken-anchor.lean` reports the anchor sentence as a started worker.
`formal/WorkerLines-broken-wraps.lean` treats `__worker-status` without `--` as a handshake.
`formal/WorkerLines-broken-scan.lean` decides the reminder before it applies the start line.
Lean rejects each of those files because `decide` proves the theorem false.
`formal/WorkerScan.tla` models `Watch.poll` in `zig/worker_status.zig`.
`StartLineSuppressesReminder` requires a polled start line to get no reminder.
`DueQueuedLineIsReminded` requires a due queued allocation with an empty log to be reminded.
`formal/WorkerScan.cfg` keeps those invariants.
The model checker finds 8 initial states, 24 states in all, and 16 distinct states.
The depth of that search is 2.
`formal/WorkerScan-broken-before.cfg` reminds before it applies the start line.
The model checker reports that `StartLineSuppressesReminder` is violated, and the finished state has `line = "start"` and `reminded = TRUE`.
`formal/WorkerScan-broken-never.cfg` never reminds.
The model checker reports that `DueQueuedLineIsReminded` is violated, and the finished state has `line = "empty"` and `reminded = FALSE`.
`zig build formal -Dtla2tools=/path/to/tla2tools.jar --summary all` runs these checks with `-noGenerateSpecTE`.
`queuedSlice` in `formal/WorkerLines.lean` covers the queued branch of `parse` in `zig/worker_status.zig`.
`waitingLen` is 10 and `reasonLen` is 33.
`sliceEnd` is the line length minus `reasonLen`, which is the end index of `line[waitingLen .. line.len - reasonLen]`.
`queued_line_without_a_job_is_ignored` says a line of 42 or 43 bytes that starts with `srun: job ` and ends with ` queued and waiting for resources` is ignored, and a line of 44 bytes with both markers yields a job.
`formal/WorkerLines-broken-queued.lean` slices that line without the length guard, and Lean rejects it because `decide` proves the theorem false.
`queued_slice_starts_before_it_ends` says the 42-byte overlap of the two markers ends at index 9, so start index 10 is past that end.
The 43-byte line ends at index 10, and the 44-byte line ends at index 11.
That theorem also says `lineLen > waitingLen + reasonLen` matches a start index strictly before the end index for every length from 0 through 79.
`formal/WorkerLines-broken-slice.lean` moves that end index one byte later, and Lean rejects it because `decide` proves the theorem false.
`acceptQueued` applies `jobId` after `queuedSlice` takes a slice.
`queued_slice_still_needs_a_job_id` says a one-byte slice holding digit 1 is a queued job, and a one-byte slice holding digit 0 is ignored.
A 42-byte line and a 43-byte line stay ignored.
A two-byte slice holding digits 1 then 0 is a queued job, and a leading zero is ignored.
`formal/WorkerLines-broken-job.lean` accepts that slice without `jobId`, and Lean rejects it because `decide` proves the theorem false.
`formal/WorkerQueued.tla` models the same queued branch of `parse`.
`QueuedLineIsSafe` requires that a queued line is never sliced past its start.
`QueuedJobIsKept` requires a line longer than both markers, with both markers present, to yield a job.
`EmptyQueuedLineIsIgnored` requires a line of 43 bytes with both markers to yield no job.
`formal/WorkerQueued.cfg` keeps those invariants.
Both markers fit on a line of 42 bytes or more.
A line shorter than 42 bytes cannot start with the 10-byte marker and end with the 33-byte marker, so `Init` keeps only feasible marker combinations.
The model checker finds 26 initial states, 78 states in all, and 52 distinct states.
The depth of that search is 2.
`formal/WorkerQueued-broken-unguarded.cfg` slices a queued line whose start index is past its end.
The model checker reports that `QueuedLineIsSafe` is violated, and the finished state has `lineLen = 42`, `starts = TRUE`, `ends = TRUE` and `outcome = "panic"`.
`formal/WorkerQueued-broken-drop.cfg` ignores a queued line that carries a job.
The model checker reports that `QueuedJobIsKept` is violated, and the finished state has `lineLen = 44`, `starts = TRUE`, `ends = TRUE` and `outcome = "none"`.
`formal/WorkerQueued-broken-empty.cfg` reports the 43-byte line as a job.
The model checker reports that `EmptyQueuedLineIsIgnored` is violated, and the finished state has `lineLen = 43`, `starts = TRUE`, `ends = TRUE` and `outcome = "job"`.
Each of those broken invariants exits 12.
`bare_queued_line_is_ignored` in `formal/WorkerLines.lean` uses the bytes of `waiting` and `reason` in `zig/worker_status.zig`.
`srun: job queued and waiting for resources` is 42 bytes and carries both markers, and `line[10 .. 42 - 33]` is `line[10 .. 9]`.
The guarded queued branch of `parse` ignores that line.
The same branch ignores the 43-byte line whose slice would be empty.
Lengths 33 through 41 put a byte of `srun: job ` and a different byte of ` queued and waiting for resources` on the same index, so no line of that length has both markers.
`formal/WorkerLines-broken-bare.lean` slices the 42-byte line, and Lean rejects it because `decide` proves the theorem false.
`queued_id_follows_job_id` says the bytes between the markers are a queued job only when they are a job id.
A one-byte `1`, job `104` and a 20-digit id are kept.
A one-byte `0`, a one-byte `a`, job `0104`, a 21-digit id and the empty slice are ignored.
`formal/WorkerLines-broken-id.lean` treats every non-empty slice as a job, and Lean rejects it because `decide` proves the theorem false.
`formal/WorkerQueuedId.tla` models the same queued branch of `parse` on those witness lines.
`QueuedSliceIsSafe` requires that the 42-byte line is not sliced backwards.
`ValidJobIsKept` requires the one-byte `1`, job `104` and a 20-digit id to be jobs.
`InvalidJobIsDropped` requires the 42-byte line, the empty slice, `0`, `a`, `0104` and the 21-digit id to be ignored.
`formal/WorkerQueuedId.cfg` keeps those invariants.
The Temporal Logic of Actions model checker finds 9 initial states, 27 states in all, and 18 distinct states.
The depth of that search is 2.
`formal/WorkerQueuedId-broken-unguarded.cfg` slices the 42-byte line.
The model checker reports that `QueuedSliceIsSafe` is violated, and the finished state has `line.name = "bare"`, `line.len = 42` and `outcome = "panic"`.
`formal/WorkerQueuedId-broken-drop.cfg` ignores a valid job id.
The model checker reports that `ValidJobIsKept` is violated, and the finished state has `line.name = "digit"`, `line.len = 44` and `outcome = "none"`.
`formal/WorkerQueuedId-broken-accept.cfg` accepts a job id whose first byte is `0`.
The model checker reports that `InvalidJobIsDropped` is violated, and the finished state has `line.name = "zero"`, `line.len = 44` and `outcome = "job"`.

`formal/StatusLines.lean` checks `unfinishedStatus`, `selectedRuns`, `statusTextWith` and `statusJsonWith` in `zig/summary.zig`.
A package status is unfinished exactly when it is not `success`.
`failed`, `pending`, `refused`, `skipped` and `interrupted` are unfinished.
`statusTextWith` with the lines flag keeps those packages in the order of the summary, and each listed triple is the easyconfig, the status and the log.
`statusTextWith` without the lines flag prints no package line.
A run without a readable summary prints no package line.
`statusJsonWith` with the lines flag stays one JSON document.
The `lines` array is the unfinished packages, in the same order as the text.
Without the lines flag, `statusJsonWith` keeps every package and adds no `lines` array.
`selectedRuns` treats an unreadable summary as a problem and a zero exit as clean.
The lines flag does not change which runs `selectedRuns` keeps, including with `--problems-only` and `--last`.
`linesFor` keeps the unfinished packages of the named target.
`formal/StatusLines-broken-success.lean` treats `success` as unfinished, and Lean rejects `success_is_not_a_line`.
`formal/StatusLines-broken-other.lean` keeps only `pending`, and Lean rejects `other_statuses_are_lines`.
`formal/StatusLines-broken-order.lean` reverses the unfinished packages, and Lean rejects `lines_keep_package_order`.
`formal/StatusLines-broken-plain.lean` prints package lines without the lines flag, and Lean rejects `plain_text_has_no_package_lines`.
`formal/StatusLines-broken-unreadable.lean` prints package lines for a missing summary, and Lean rejects `unreadable_summary_has_no_package_lines`.
`formal/StatusLines-broken-json-doc.lean` emits a second JSON document when the lines flag is set, and Lean rejects `json_stays_one_document`.
`formal/StatusLines-broken-json-lines.lean` puts every package in `lines`, and Lean rejects `json_lines_are_the_unfinished_packages`.
`formal/StatusLines-broken-json-keep.lean` drops the packages when the lines flag is absent, and Lean rejects `json_without_lines_keeps_every_package`.
`formal/StatusLines-broken-problem.lean` treats an unreadable run as clean, and Lean rejects `unreadable_run_is_a_problem`.
`formal/StatusLines-broken-selection.lean` shortens `--last` when the lines flag is set, and Lean rejects `selection_ignores_lines`.
`formal/StatusLines-broken-target.lean` lists every target when one target is named, and Lean rejects `target_lines_stay_on_that_target`.
`formal/StatusLines.tla` models `statusTextWith` and `statusJsonWith` in `zig/summary.zig`.
`cmdStatus` in `zig/eb_pipeline.zig` passes `--lines` to `statusTextWith` and `statusJsonWith`.
The package list in that model is `failed`, then `success`, then `pending`.
`SuccessIsOmitted` says a success package is not listed.
`UnfinishedIsListed` says a readable run with the lines flag lists both unfinished packages.
`UnreadableHasNoLines` says an unreadable run lists none.
`RunBeforeTarget` says the target step follows the run step.
`TargetBeforeLines` says a package line follows the target step.
`PlainOmitsLines` says a run without the lines flag lists none.
`JsonStaysDocument` says the finished status is one JSON document.
`formal/StatusLines.cfg` sets every mutant constant to false.
The model checker finds 4 initial states, generates 22 states, finds 18 distinct states, and reaches depth 7.
The average outdegree is 1, the minimum is 0, the maximum is 1, and the 95th percentile is 1.
The fingerprint estimate is 3.9E-18.
`formal/StatusLines-broken-success.cfg` lists the success package.
The model checker reports that `SuccessIsOmitted` is violated, with `successListed = TRUE`, `lines = TRUE` and `phase = "pkg"`.
`formal/StatusLines-broken-unfinished.cfg` drops both unfinished packages.
The model checker reports that `UnfinishedIsListed` is violated, with `phase = "done"`, `lines = TRUE` and `unfinishedListed = 0`.
`formal/StatusLines-broken-unreadable.cfg` lists packages for an unreadable run.
The model checker reports that `UnreadableHasNoLines` is violated, with `readable = FALSE`, `phase = "done"` and `unfinishedListed = 2`.
`formal/StatusLines-broken-run.cfg` emits the target step before the run step.
The model checker reports that `RunBeforeTarget` is violated, with `sawRun = FALSE` and `sawTarget = TRUE`.
`formal/StatusLines-broken-order.cfg` emits a package line before the target step.
The model checker reports that `TargetBeforeLines` is violated, with `sawTarget = FALSE` and `unfinishedListed = 1`.
`formal/StatusLines-broken-plain.cfg` lists unfinished packages when the lines flag is false.
The model checker reports that `PlainOmitsLines` is violated, with `lines = FALSE`, `phase = "done"` and `unfinishedListed = 2`.
`formal/StatusLines-broken-json.cfg` writes two JSON documents when the lines flag is set.
The model checker reports that `JsonStaysDocument` is violated, with `lines = TRUE`, `phase = "done"` and `docs = 2`.

`formal/StatusLineCount.lean` checks `unfinishedCount`, `statusTextWith` and `statusJsonWith` in `zig/summary.zig`.
`statusJsonWith` in `zig/summary.zig` uses the same count.
`other` is every package status other than `success` and `failed`.
A package whose status is `success` adds nothing to the unfinished count.
Any other status adds one.
When `statusTextWith` is asked for lines and the summary is readable, the listed count equals that unfinished count.
Without that request, the listed count is 0.
An unreadable summary lists 0 packages.
The text count and the JSON count are the same number.
The unfinished count plus the success count equals the number of packages.
`formal/StatusLineCount-broken-lines.lean` makes the listed count one larger than the unfinished count.
Lean rejects that count.
`formal/StatusLineCount-broken-flag.lean` lists packages when lines were not requested.
Lean rejects that listing.
`formal/StatusLineCount-broken-unreadable.lean` lists packages from an unreadable summary.
Lean rejects that listing.
`formal/StatusLineCount-broken-success.lean` counts a following `success` package.
Lean rejects that count.
`formal/StatusLineCount-broken-other.lean` leaves out a package whose status is `other`.
Lean rejects that omission.
`formal/StatusLineCount-broken-partition.lean` counts a `failed` package as a success.
Lean rejects that partition.
`formal/StatusLineCount-broken-json.lean` makes the JSON count one larger than the text count.
Lean rejects that split, and `rfl` fails.
`formal/StatusLineCount-broken-bound.lean` adds two to the unfinished count for each `success` package.
Lean rejects that bound.
`formal/StatusLineCount-broken-all.lean` adds two to the success count for each `success` package.
Lean rejects that partition for every list, and `omega` fails.
`formal/StatusLineCount.tla` is the Temporal Logic of Actions model of `unfinishedCount` and `statusTextWith` in `zig/summary.zig`.
`statusJsonWith` in `zig/summary.zig` uses the same count.
`LinesMatchUnfinished` says a finished listing that was asked for lines, of a readable summary, has a text count equal to the number of packages whose status is not `success`.
`NoLinesWithoutFlag` says a finished listing that was not asked for lines has a text count of 0.
`NoLinesWhenUnreadable` says a finished listing of an unreadable summary has a text count of 0.
`TextMatchesJson` says the text count and the JSON count are equal.
`Partition` says the unfinished count plus the success count equals the number of packages.
`formal/StatusLineCount.cfg` sets every mutant constant to false.
The model checker finds 108 initial states, 540 generated states and 432 distinct states.
The depth of that search is 4.
`formal/StatusLineCount-broken-success.cfg` counts a success package as a line.
The model checker reports that `LinesMatchUnfinished` is violated.
`formal/StatusLineCount-broken-other.cfg` drops a package whose status is neither `success` nor `failed`.
The model checker reports that `LinesMatchUnfinished` is violated.
`formal/StatusLineCount-broken-lie.cfg` counts an unfinished package twice.
The model checker reports that `LinesMatchUnfinished` is violated.
`formal/StatusLineCount-broken-hidden.cfg` lists packages when lines were not requested.
The model checker reports that `NoLinesWithoutFlag` is violated.
`formal/StatusLineCount-broken-unreadable.cfg` lists packages for an unreadable summary.
The model checker reports that `NoLinesWhenUnreadable` is violated.
`formal/StatusLineCount-broken-json.cfg` leaves the JSON count at 0 while the text count moves.
The model checker reports that `TextMatchesJson` is violated.
`formal/StatusLineCount-broken-partition.cfg` counts a success package in the unfinished count and in the success count.
The model checker reports that `Partition` is violated.

`formal/StatusLineOrder.tla` models `statusTextWith` in `zig/summary.zig`.
`selectedRuns` has already chosen this run.
Package 1 failed on target 1, package 2 succeeded on target 1, and package 3 is pending on target 2.
`SuccessStaysOut` says a success package is not printed.
`UnfinishedPresent` says a readable run with `--lines` prints the failed package and the pending package.
`SummaryOrder` says those packages stay in the order of the summary.
`QuietWithoutLines` says no package is printed when `--lines` is absent.
`ErrorOmitsPackages` says an unreadable summary prints no package.
`TargetPrecedesPackage` says a package line follows its target line.
`RunLineStays` says a readable run keeps its run line.
`ErrorLineStays` says an unreadable summary keeps its error line and does not gain a run line.
`formal/StatusLineOrder.cfg` sets every mutant constant to false.
The model checker finds 4 initial states, 18 generated states and 14 distinct states.
The depth of that search is 5.
`formal/StatusLineOrder-broken-success.cfg` sets `AdmitSuccess`.
The model checker reports that `SuccessStaysOut` is violated after 14 generated states and 12 distinct states at depth 4.
`formal/StatusLineOrder-broken-failed.cfg` sets `SkipFailed`.
The model checker reports that `UnfinishedPresent` is violated after 16 generated states and 14 distinct states at depth 5.
`formal/StatusLineOrder-broken-order.cfg` sets `Reverse`.
The model checker reports that `SummaryOrder` is violated after 14 generated states and 12 distinct states at depth 4.
`formal/StatusLineOrder-broken-off.cfg` sets `PrintWhenOff`.
The model checker reports that `QuietWithoutLines` is violated after 10 generated states and 9 distinct states at depth 3.
`formal/StatusLineOrder-broken-error.cfg` sets `ListOnError`.
The model checker reports that `ErrorOmitsPackages` is violated after 11 generated states and 11 distinct states at depth 3.
`formal/StatusLineOrder-broken-target.cfg` sets `LinesBeforeTarget`.
The model checker reports that `TargetPrecedesPackage` is violated after 12 generated states and 10 distinct states at depth 3.
`formal/StatusLineOrder-broken-run.cfg` sets `DropRun`.
The model checker reports that `RunLineStays` is violated after 16 generated states and 14 distinct states at depth 5.
`formal/StatusLineOrder-broken-errline.cfg` sets `ErrorBecomesRun`.
The model checker reports that `ErrorLineStays` is violated after 5 generated states and 5 distinct states at depth 2.

`formal/StatusCompare.lean` checks `differingPackages` and `compareRuns` in `zig/summary.zig`.
`compareRuns` takes the newest log stamp under the log root from `selectedRuns` with last count 1 and problems-only off.
`--target` narrows both summaries and does not replace that stamp with an older run.
`newest_run_is_the_greatest_stamp` says the newest run is the greatest log stamp.
`empty_log_root_has_no_newest` says an empty log root has no newest run.
`flags_keep_the_newest_and_the_named_run` says `--last`, `--problems-only` and `--lines` leave the newest run and the named run.
`formal/StatusCompare-broken-newest.lean` picks the least stamp.
`formal/StatusCompare-broken-flags.lean` lets those flags pick the least stamp.
`cmdStatus` in `zig/eb_pipeline.zig` passes `--compare` to `compareRuns`.
A package identity is the target, the easyconfig, the unit and the phase.
`differingPackages` reports an identity when the two runs carry different statuses for it.
A package that only one run has is reported, and the missing side is absent.
`a_run_compared_with_itself_reports_no_differing_package` says `differing sample sample = []`.
`a_changed_status_is_a_differing_package` says a status change on identity 1 is the only difference.
`a_package_only_one_run_has_differs` says identities 1 and 3 differ when the other run has only identity 2.
`a_list_compared_with_itself_reports_no_differing_package` says `differing pkgs pkgs = []` for every list of packages.
`formal/StatusCompare-broken-self.lean` reports every identity, and Lean rejects `a_run_compared_with_itself_reports_no_differing_package`.
The theorem text is the same as in `formal/StatusCompare.lean`.
`formal/StatusCompare.tla` is the Temporal Logic of Actions model of `differingPackages` and `compareRuns` in `zig/summary.zig`.
`WritesNoResultFile` says the comparison does not add `result.json`.
`Compare` leaves the file set unchanged when `WriteResult` is false.
`SelfReportsNoDifference` says a comparison of a run with itself reports no differing package.
`NewestIsNewestStamp` says the compared run is stamp 2, the newest log stamp.
`FlagsKeepComparedRuns` says `--last`, `--problems-only` and `--lines` leave that newest stamp in place.
`formal/StatusCompare.cfg` sets `WriteResult`, `ReportSame`, `PickOlder` and `ApplyFlags` to false.
The model checker finds 16 initial states, generates 48 states, finds 32 distinct states, and reaches depth 2.
`formal/StatusCompare-broken-write.cfg` sets `WriteResult` to true.
The model checker reports that `WritesNoResultFile` is violated, with `phase = "done"` and `files = {"summary.json", "result.json"}`.
That search generates 17 states, finds 17 distinct states, and reaches depth 2.
`formal/StatusCompare-broken-self.cfg` sets `ReportSame` to true.
The model checker reports that `SelfReportsNoDifference` is violated.
That search generates 25 states, finds 25 distinct states, and reaches depth 2.
`formal/StatusCompare-broken-newest.cfg` sets `PickOlder` to true.
The model checker reports that `NewestIsNewestStamp` is violated by the initial state, with `newest = 1`.
`formal/StatusCompare-broken-flags.cfg` sets `ApplyFlags` to true.
The model checker reports that `FlagsKeepComparedRuns` is violated, with `flag = "last"` and `newest = 1`.
That search generates 17 states, finds 17 distinct states, and reaches depth 2.
`target_does_not_replace_the_newest_stamp` says `--target` leaves the newest stamp in place when that run has no directory and the named run has one.
`a_compared_run_with_no_directory_is_refused` says either compared run with no directory for `--target` is refused.
`a_compared_summary_with_no_entry_is_refused` says either compared summary with no entry for that target is refused when both directories exist.
`formal/StatusCompare-broken-target-stamp.lean` replaces the newest stamp with the named stamp.
Lean rejects `target_does_not_replace_the_newest_stamp`.
The theorem text is the same as in `formal/StatusCompare.lean`.
`formal/StatusCompare-broken-target-dir.lean` ignores a missing target directory.
Lean rejects `a_compared_run_with_no_directory_is_refused`.
The theorem text is the same as in `formal/StatusCompare.lean`.
`formal/StatusCompare-broken-target-entry.lean` ignores a missing summary entry.
Lean rejects `a_compared_summary_with_no_entry_is_refused`.
The theorem text is the same as in `formal/StatusCompare.lean`.
`formal/StatusCompareTarget.tla` is the Temporal Logic of Actions model of `narrowComparable` and `loadComparable` in `zig/summary.zig`.
`compareRuns` calls `selectedRuns` before those checks.
`TargetKeepsNewestStamp` says `--target` leaves stamp 2, the newest log stamp.
`MissingDirectoryExits` says a compared run with no directory for `--target` exits 1.
`MissingEntryExits` says a compared summary with no entry for that target exits 1.
`formal/StatusCompareTarget.cfg` sets `ReplaceNewest`, `IgnoreMissingDir` and `IgnoreMissingEntry` to false.
The model checker finds 40 initial states, generates 120 states, finds 80 distinct states, and reaches depth 2.
`formal/StatusCompareTarget-broken-stamp.cfg` sets `ReplaceNewest` to true.
The model checker reports that `TargetKeepsNewestStamp` is violated, with `newest = 1`.
That search generates 63 states, finds 63 distinct states, and reaches depth 2.
`formal/StatusCompareTarget-broken-dir.cfg` sets `IgnoreMissingDir` to true.
The model checker reports that `MissingDirectoryExits` is violated, with `code = 0`, `dirN = FALSE` and `dirA = FALSE`.
That search generates 66 states, finds 66 distinct states, and reaches depth 2.
`formal/StatusCompareTarget-broken-entry.cfg` sets `IgnoreMissingEntry` to true.
The model checker reports that `MissingEntryExits` is violated, with `code = 0`, `dirN = TRUE` and `dirA = TRUE`.
That search generates 71 states, finds 71 distinct states, and reaches depth 2.
`a_missing_summary_names_the_run_that_lacks_it` says a compared run with no `summary.json` is reported with that run's stamp, for the newest run and for the named run.
`formal/StatusCompare-broken-missing.lean` drops the stamp from the named run's missing-summary error.
Lean rejects `a_missing_summary_names_the_run_that_lacks_it`.
The theorem text is the same as in `formal/StatusCompare.lean`.
`formal/StatusCompareMissing.tla` is the Temporal Logic of Actions model of the missing-summary error of `loadComparable` and `compareRuns` in `zig/summary.zig`.
`MissingSummaryNamesRun` says the error names the stamp of the run that has no `summary.json`.
`formal/StatusCompareMissing.cfg` sets `DropStamp` to false.
The model checker finds 4 initial states, generates 12 states, finds 8 distinct states, and reaches depth 2.
`formal/StatusCompareMissing-broken-stamp.cfg` sets `DropStamp` to true.
The model checker reports that `MissingSummaryNamesRun` is violated, with `report = -1`.
That search generates 7 states, finds 7 distinct states, and reaches depth 2.
Each model-checker invocation passes `-noGenerateSpecTE`.

`formal/IntegrationSmoke.lean` covers `run` in `examples/integration-smoke.zig`.
`stepMayFollow` returns true when the earlier step's rank is below the later step's rank.
`load_follows_download` says download stays ahead of loading EESSI.
On a host with no mount, `maybeReexec` downloads the tools before the re-exec.
The inner `run` reuses those tools and then loads EESSI.
Download stays ahead of that load.
`installTool` still verifies the checksum before it installs a release, and the inner run does not install again.
`done_follows_cvmfs` says the cvmfs step stays ahead of the done step.
`download_does_not_follow_done` says a finished run stays past download.
`steps_increase` says each step in the run follows the one before it.
`reexecFollows` models the no-mount path in `maybeReexec`.
Apptainer is found before the host download.
The host download finishes before `apptainer exec`.
The inner run reuses that download before it loads EESSI.
`exec_follows_the_host_download` says the re-exec stays after that download.
`load_follows_reuse` says load stays after the reuse.
`reuseAllowed` models `reuseDownloaded`.
Reuse requires `SMOKE_INSIDE_APPTAINER`, `SMOKE_TOOLS_READY=1`, and the six tool binaries.
`formal/IntegrationSmoke-broken-reexec.lean` runs the re-exec before the host download.
Lean rejects that order because `decide` proves `exec_follows_the_host_download` false.
`formal/IntegrationSmoke-broken-reuse.lean` reuses the tools outside the image.
Lean rejects that reuse because `decide` proves `reuse_outside_the_image_is_refused` false.
`installAllowed` in `formal/ComparatorChallenges/IntegrationSmokeModel.lean` models the check in `verifyChecksum`, which `installTool` runs before it installs a release.
A release is installed only when a checksum entry was found and the digest matched.
`checksumFor` is the checksum-file scan of the same name in `examples/integration-smoke.zig`.
A plain entry and a starred entry for `SmokeStamp` both yield `abc`.
An entry for another name yields nothing.
`shardAccepted` accepts a shard exit of 0 or 3 and refuses 1 and 2.
`stubRecorded` accepts `list`, `transaction`, `publish` and `abort`, and refuses any other operation.
`stubTrace` is the call log a passing `eb-cvmfs` run writes, and that log ends in `publish`.
`formal/IntegrationSmoke-broken-order.lean` swaps the ranks of download and loading EESSI.
Lean rejects that order because `decide` proves `load_follows_download` false.
`formal/IntegrationSmoke-broken-checksum.lean` installs a release when either flag is set.
Lean rejects that gate because `decide` proves `unchecked_release_is_not_installed` false.
`formal/IntegrationSmoke-broken-shard.lean` accepts a shard exit of 1.
Lean rejects that exit because `decide` proves `shard_one_is_refused` false.
`formal/IntegrationSmoke-broken-stub.lean` records the operation `nope`.
Lean rejects that record because `decide` proves `stub_unknown_is_refused` false.
`formal/IntegrationSmoke-broken-star.lean` keeps the star on a checksum name.
Lean rejects that scan because `decide` proves `starred_name_matches` false.
`formal/IntegrationSmoke-broken-trace.lean` drops `publish` from the stub log.
Lean rejects that log because `decide` proves `stub_trace_publishes` false.
`formal/IntegrationSmoke.tla` is the Temporal Logic of Actions model of the same run.
`Reuse` reuses a ready host download and enters load with the checksum match from that download.
`ReuseUnmatched` records that match as failed.
`StepsInOrder` says a step stays, advances by one, or stops at the refused state.
`InstallNeedsChecksum` says a step past download has a checksum that matched.
`ShardAccepted` says a step at the stub or at done saw a shard exit of 0 or 3.
`StubPublishes` says the done step has published.
`formal/IntegrationSmoke.cfg` sets every mutant constant to false.
`ToolsReady` and `ReuseUnmatched` are false there, so the run checks the download instead of reusing it.
The model checker finds 1 initial state, 27 generated states and 24 distinct states.
The depth of that search is 16.
`formal/IntegrationSmoke-reexec.cfg` sets `ToolsReady` and leaves `ReuseUnmatched` false.
The model checker finds 1 initial state, 28 generated states and 24 distinct states.
Reuse reaches load in one step, so the search depth is 15.
`formal/IntegrationSmoke-broken-reuse.cfg` sets `ToolsReady` and `ReuseUnmatched`.
The model checker reports that `InstallNeedsChecksum` is violated after 4 generated states and 4 distinct states at depth 2.
`formal/IntegrationSmoke-broken-order.cfg` sets `SkipStep`, so the stamp step jumps to rotate.
The model checker reports that `StepsInOrder` is violated after 10 generated states and 9 distinct states at depth 7.
That violation is an action property, so the model checker exits 13.
`formal/IntegrationSmoke-broken-checksum.cfg` sets `InstallUnchecked`.
The model checker reports that `InstallNeedsChecksum` is violated after 4 generated states and 4 distinct states at depth 2.
`formal/IntegrationSmoke-broken-stub.cfg` sets `StubSkipsPublish`.
The model checker reports that `StubPublishes` is violated after 22 generated states and 21 distinct states at depth 15.
`formal/IntegrationSmoke-broken-shard.cfg` sets `AcceptBadShard`.
The model checker reports that `ShardAccepted` is violated after 15 generated states and 14 distinct states at depth 11.

`machineName` in `formal/ComparatorChallenges/IntegrationSmokeModel.lean` models `machine` in `examples/integration-smoke.zig`.
`machine` copies the architecture that `machineOf` accepts into the arena, so the name the caller reads after `machine` returns is that architecture.
`machine_returns_accepted_architecture` says the returned machine name is the accepted architecture for `x86_64`, `aarch64` and `arm64`.
`failed_uname_is_refused` says a failed `uname` stops `machine`.
`workDir` in `formal/ComparatorChallenges/IntegrationSmokeModel.lean` models `workDir` in `examples/integration-smoke.zig`, which `makeWork` uses for both of its return paths.
`relative_work_is_resolved` says a relative work directory is resolved against the current working directory and becomes absolute.
`absolute_work_stays` says an absolute work directory stays as it is.
`formal/IntegrationSmoke-broken-machine.lean` returns the reused stack memory as the machine name.
Lean rejects that name because `decide` proves `machine_returns_accepted_architecture` false.
`formal/IntegrationSmoke-broken-uname.lean` ignores a failed `uname`.
Lean rejects that because `decide` proves `failed_uname_is_refused` false.
`formal/IntegrationSmoke-broken-work.lean` returns a relative work directory unchanged.
Lean rejects that directory because `decide` proves `relative_work_is_resolved` false.
`formal/IntegrationSmokeInputs.tla` is the Temporal Logic of Actions model of `machine`, `machineOf` and `makeWork`.
`MachineIsAccepted` says the machine name the caller reads after the stack is reused is the accepted architecture.
`FailedUnameFails` says a failed `uname` does not return a machine name.
`WorkIsAbsolute` says the work directory is absolute.
`RelativeWorkIsResolved` says a relative work directory is resolved against the current working directory.
`AbsoluteWorkStays` says an absolute work directory stays as it is.
`formal/IntegrationSmokeInputs.cfg` sets every mutant constant to false.
The model checker finds 48 initial states, 210 generated states and 162 distinct states.
The depth of that search is 4.
`formal/IntegrationSmokeInputs-broken-machine.cfg` sets `DangleStack`, so the caller reads the reused stack.
The model checker reports that `MachineIsAccepted` is violated after 169 generated states and 145 distinct states at depth 4.
`formal/IntegrationSmokeInputs-broken-uname.cfg` sets `IgnoreUnameFailure`.
The model checker reports that `FailedUnameFails` is violated after 97 generated states and 97 distinct states at depth 3.
`formal/IntegrationSmokeInputs-broken-work.cfg` sets `KeepRelativeWork`.
The model checker reports that `WorkIsAbsolute` is violated after 49 generated states and 49 distinct states at depth 2.

`formal/ModuleExec.lean` covers `runModuleExec` in `zig/native_exec.zig` and `locate` in `zig/module_setup.zig`.
The module command comes from the setup file when `EB_PIPELINE_SHELL_INIT` names one.
A named setup file with no module command refuses, and `__module-exec` stops there.
Otherwise the command comes from `EB_PIPELINE_LMOD_CMD`, then from Lmod discovery, then from `MODULES_CMD`, then from a known setup file.
Nothing found refuses.
No phase of `__module-exec` starts a shell.
`--shell` is accepted and ignored.
Lmod is applied through lmod python, and Environment Modules is applied through modulecmd python.
The operations are purge, then use when `EESSI_SITE_BOOTSTRAP_MODULEPATH` is set and not empty, then load.
The command runs only after those operations succeed.
After a failed load, the run stops.
`formal/ModuleExec-broken-shell.lean` starts a shell while locating the module command and honors `--shell`.
`formal/ModuleExec-broken-setup.lean` ignores the setup file.
`formal/ModuleExec-broken-exec.lean` runs the command after a failed load.
`setupCommand` in `formal/ModuleExec.lean` is the command `applySetupFile` returns for one setup file.
`setupCommand` takes Lmod beside the file, then a modulecmd named in the file, then a sourced file's command, then an `LMOD_CMD` this file assigns, then a `MODULES_CMD` this file assigns.
`setupCommand` reads `LMOD_CMD` and `MODULES_CMD` only from assignments in this file.
`formal/ModuleExec-broken-ambient.lean` takes an ambient `LMOD_CMD` or `MODULES_CMD` when the file names no command.
`formal/ModuleExec-broken-sourced.lean` takes an `LMOD_CMD` or `MODULES_CMD` this file assigns before a sourced file's command.
`eessiLmodRepo` in `formal/ModuleExec.lean` is the repository `eessiLmod` takes Lmod from, and `eessiModulePathRepo` is the repository of `MODULEPATH`.
Both are `EESSI_CVMFS_REPO` when it is set, and otherwise `/cvmfs/software.eessi.io`, as in EESSI's own `init/lmod/sh`.
`formal/ModuleExec-broken-eessi.lean` takes Lmod from the init file's repository.
`modulecmdOf` in `formal/ModuleExec.lean` is the modulecmd path `applySetupFile` takes: the first one outside a `#` comment that is executable.
`formal/ModuleExec-broken-comment.lean` takes a modulecmd path named in a comment.
`formal/ModuleExec-broken-first.lean` tries only the first modulecmd path outside a comment.
`assignedCommandReady` in `formal/ModuleExec.lean` is whether the `LMOD_CMD` or `MODULES_CMD` this file assigns resolves, whatever a sourced file left behind.
`formal/ModuleExec-broken-leftover.lean` reads the value a sourced file left behind instead.
`formal/ModuleExec-broken-choose.lean` returns `.lmod` for a site Lmod, `.knownSetup` for a discovered Lmod, `.refused` for a known setup, and `.setup` when every flag is false.
`formal/ModuleExec-broken-locate.lean` returns `.lmod` for a site Lmod, `.modules` for a discovered Lmod, `.knownSetup` for Environment Modules, `.refused` for a known setup, and `.setup` when every flag is false.
`formal/ModuleExec-broken-none.lean` returns no command from the setup file.
`formal/ModuleExec-broken-phase.lean` skips the next module operation after purge, use and load.
`formal/ModuleExec-broken-stop.lean` stops when a module command is found and purges when none is found.
`formal/ModuleExec-broken-miss.lean` runs the command when no module command was found, and it skips the command when the module operations succeeded.
`formal/ModuleExec-broken-runner.lean` applies Lmod through modulecmd python and Environment Modules through a shell.
Each broken Lean file keeps the theorems word for word, including `by decide`, and mutates the model.
`formal/ModuleExec.tla` is the Temporal Logic of Actions model of the same shell, setup file, applier, load and phase order.
`NoShell` says the run starts no shell.
`SetupFirst` says a module command that locate finds comes from the setup file.
`ExecNeedsLoad` says a module command that locate finds stops after a failed load.
`OpsInOrder` allows a step to stay, to advance by one, or to stop when no module command is found.
`RefusedStays` says a refused locate leaves the command unrun.
`CommandAfterLoad` says the command runs only when the load succeeded.
`PythonApplier` says the applier is `none` or `python`.
`formal/ModuleExec.cfg` keeps those invariants.
`formal/ModuleExec-broken-shell.cfg` starts a shell while locating the module command.
`formal/ModuleExec-broken-setup.cfg` ignores the setup file.
`formal/ModuleExec-broken-exec.cfg` sets `ExecAfterFailedLoad`, and the model checker reports that `ExecNeedsLoad` is violated.
`formal/ModuleExec-broken-order.cfg` sets `SkipUse`, so the use step jumps to exec and load is left out of that step.
`formal/ModuleExec-broken-applier.cfg` applies the module command through a shell.
`formal/ModuleExec-broken-command.cfg` sets `ExecAfterFailedLoad`, and the model checker reports that `CommandAfterLoad` is violated.
`formal/ModuleExec-broken-refused.cfg` runs the command after a refused locate.

`formal/SetupFile.tla` is the Temporal Logic of Actions model of `applySetupFile`.
`NoAmbient` says `applySetupFile` returns a command from the setup file or no command.
`UnnamedSetupRefuses` says a setup file with no command returns no command.
`SourcedBeforeAssigned` says a sourced file's command comes before an `LMOD_CMD` or `MODULES_CMD` this file assigns.
`AssignedSurvivesSource` says that when no sourced file returns a command, the `LMOD_CMD` or `MODULES_CMD` this file assigns is taken, even if a sourced file left another value behind.
`formal/SetupFile.cfg` keeps those invariants.
`formal/SetupFile-broken-ambient.cfg` sets `TakeAmbient`, and the model checker reports that `NoAmbient` is violated.
`formal/SetupFile-broken-sourced.cfg` sets `AssignedFirst`.
The model checker reports that `SourcedBeforeAssigned` is violated after 1177 generated states and 1177 distinct states at depth 2.
`formal/SetupFile-broken-unnamed.cfg` sets `TakeAmbient`.
The model checker reports that `UnnamedSetupRefuses` is violated after 1027 generated states and 1027 distinct states at depth 2.
`formal/SetupFile-broken-leftover.cfg` sets `ReadLeftover`.
The model checker reports that `AssignedSurvivesSource` is violated after 1050 generated states and 1050 distinct states at depth 2.

`formal/EessiRepo.tla` is the Temporal Logic of Actions model of `eessiRoot`, `eessiLmod` and `applyEessi`.
`SameRepository` says Lmod and `MODULEPATH` come from one repository.
`LmodFromRoot` says that repository is `EESSI_CVMFS_REPO` when it is set, and otherwise `/cvmfs/software.eessi.io`.
`formal/EessiRepo.cfg` keeps those invariants.
`formal/EessiRepo-broken-same.cfg` sets `LmodFromInitFile`, and the model checker reports that `SameRepository` is violated after 7 generated states and 7 distinct states at depth 2.
`formal/EessiRepo-broken-root.cfg` sets `LmodFromInitFile`, and the model checker reports that `LmodFromRoot` is violated after 7 generated states and 7 distinct states at depth 2.

`formal/ModulesCmd.tla` is the Temporal Logic of Actions model of `modulesCmdAfter` and the modulecmd loop of `applySetupFile`.
`CommentNamesNothing` says a modulecmd path in a `#` comment is never the command.
`LaterCandidateTried` says a later executable modulecmd path is taken when the earlier one is missing.
`formal/ModulesCmd.cfg` keeps those invariants.
`formal/ModulesCmd-broken-comment.cfg` sets `ReadComments`, and the model checker reports that `CommentNamesNothing` is violated after 20 generated states and 20 distinct states at depth 2.
`formal/ModulesCmd-broken-first.cfg` sets `FirstOnly`, and the model checker reports that `LaterCandidateTried` is violated after 18 generated states and 18 distinct states at depth 2.

`TypeOK` in `formal/ModuleExec.tla`, `formal/SetupFile.tla`, `formal/EessiRepo.tla` and `formal/ModulesCmd.tla` keeps each variable inside its model.
`formal/ModuleExec-broken-type.cfg`, `formal/SetupFile-broken-type.cfg`, `formal/EessiRepo-broken-type.cfg` and `formal/ModulesCmd-broken-type.cfg` set `LoseType`.
The model checker reports that `TypeOK` is violated on each of those configs.

`formal/FuzzInputs.lean` covers `staysInside` in `zig/fuzz_scratch.zig`, `writeJsonString` in `zig/common.zig`, `fromHex32` in `zig/attest.zig`, `parseReport` and `parseItem` in `zig/batch.zig`, `trimUnicode` in `zig/list.zig`, `digestFromLog` in `zig/resume.zig`, `EnvMap.put` in `zig/resolve.zig` and the `zig build fuzz` step.
`scratch_gate_stays_inside` says an accepted fuzz open stays inside the scratch root.
`scratch_gate_refuses_link` says a symbolic link on the way is refused.
`json_string_round_trip` says a written JSON string reads back as the same bytes.
`hex_round_trip` says lowercase hexadecimal reads back and an uppercase digit is refused.
`report_exit_fits` says an accepted batch report `exit_code` fits in 32 bits.
`fuzz_step_is_safe` says the fuzz step uses safe optimization.
`fuzz_step_is_bounded` says the default fuzz limit is from 1 to 1000000.
`corpus_then_empty_replayed` says the corpus is replayed and then the empty input.
`trim_keeps_invalid_tail` says an invalid UTF-8 tail is kept and the trim returns.
`trim_drops_trailing_whitespace` says valid Unicode whitespace at the end is still trimmed.
`rejected_item_releases_argv` says a rejected `parseItem` releases `argv`.
`rejected_item_releases_env` says a rejected `parseItem` releases `env_map`.
`accepted_item_hands_over` says an accepted `parseItem` hands `argv` and `env_map` to the caller.
`digest_releases_log_text` says `digestFromLog` releases the log text on every return.
`digest_releases_hash_file` says `digestFromLog` releases the hash file on every return.
`digest_releases_os_error` says `digestFromLog` releases a formatted OS error.
`digest_hands_result` says `digestFromLog` hands its digest or its message to the caller.
`duplicate_env_releases_spare_key` says `EnvMap.put` releases the spare key copy of a duplicate key.
`duplicate_env_releases_replaced_value` says `EnvMap.put` releases the value a duplicate key replaces.
`duplicate_env_keeps_latest` says a duplicate key stores the latest value.
`gzip_round_trip_agrees` says the archive check accepts a gzip of a tar exactly when it accepts that tar.
`gunzip_refuses_non_gzip` says the archive check refuses a `.tar.gz` whose bytes lack the gzip magic.
`gunzip_refuses_trailing_bytes` says the archive check refuses a gzip followed by trailing bytes.
`split_args_keeps_plain_token` says `splitArgs` keeps a plain token as one word.
`shell_parse_names_shells` says `Shell.parse` names bash, zsh and fish and refuses any other name.
`lmod_reads_status_document` says `parseLmodJson` reads an Lmod document whose status is true.
`manifest_absolute_directory_refused` says the manifest gate refuses an absolute directory.
Each of the twenty-seven `formal/FuzzInputs-broken-*.lean` files changes one part of that model and keeps one theorem.
Lean rejects each of those files.
`formal/ComparatorChallenges/` holds the trusted statements of those theorems.
`zig build comparator` checks `formal/FuzzInputs.lean` against them.

`formal/FuzzInputs.tla` models the fuzz step, the JSON string encoder and the batch report exit code.
`formal/FuzzInputs.cfg` satisfies `TypeOK`, `FuzzUsesSafe`, `FuzzBounded`, `CorpusReplayed`, `JsonRoundTrip` and `ReportExitFits`.
The model checker finds 320 initial states, 1280 generated states and 960 distinct states.
The depth of that search is 3.
`formal/FuzzInputs-broken-type.cfg` violates `TypeOK`.
`formal/FuzzInputs-broken-safe.cfg` violates `FuzzUsesSafe`.
`formal/FuzzInputs-broken-bound.cfg` violates `FuzzBounded`.
`formal/FuzzInputs-broken-corpus.cfg` violates `CorpusReplayed`.
`formal/FuzzInputs-broken-json.cfg` violates `JsonRoundTrip`.
`formal/FuzzInputs-broken-exit.cfg` violates `ReportExitFits`.

`formal/ScratchGate.tla` models `staysInside` in `zig/fuzz_scratch.zig`.
`ScratchStaysInside` says an opened fuzz path stays inside the scratch root.
`LinkRefused` says a symbolic link is not opened.
`AbsoluteManifestRefused` says an absolute manifest directory is not opened.
`formal/ScratchGate.cfg` satisfies `TypeOK`, `ScratchStaysInside`, `LinkRefused` and `AbsoluteManifestRefused`.
The model checker finds 5 initial states, 15 generated states and 10 distinct states.
The depth of that search is 2.
`formal/ScratchGate-broken-type.cfg` violates `TypeOK`.
`formal/ScratchGate-broken-open.cfg` violates `ScratchStaysInside`.
`formal/ScratchGate-broken-link.cfg` violates `LinkRefused`.
`formal/ScratchGate-broken-absolute.cfg` violates `AbsoluteManifestRefused`.

`formal/TrimUnicode.tla` models the trailing trim of `trimUnicode` in `zig/list.zig`.
`TrimNoAbort` says the trim returns on every input.
`InvalidTailKept` says an invalid UTF-8 tail is kept.
`TrailingSpaceTrimmed` says valid Unicode whitespace at the end is trimmed.
`formal/TrimUnicode.cfg` satisfies `TypeOK`, `TrimNoAbort`, `InvalidTailKept` and `TrailingSpaceTrimmed`.
The model checker finds 399 initial states, 1197 generated states and 798 distinct states.
The depth of that search is 2.
`formal/TrimUnicode-broken-type.cfg` violates `TypeOK`.
`formal/TrimUnicode-broken-abort.cfg` violates `TrimNoAbort`.
`formal/TrimUnicode-broken-tail.cfg` violates `InvalidTailKept`.
`formal/TrimUnicode-broken-space.cfg` violates `TrailingSpaceTrimmed`.

`formal/LeakRelease.tla` models the owned memory of `parseItem` in `zig/batch.zig` and `digestFromLog` in `zig/resume.zig`.
`RejectedItemReleasesArgv` and `RejectedItemReleasesEnv` say a rejected `parseItem` releases `argv` and `env_map`.
`AcceptedItemHandsOver` says an accepted `parseItem` hands both to the caller.
`DigestReleasesLog`, `DigestReleasesHash` and `DigestReleasesOsError` say `digestFromLog` releases the log text, the hash file and a formatted OS error.
`DigestHandsResult` says `digestFromLog` hands its digest or its message to the caller.
`formal/LeakRelease.cfg` satisfies `TypeOK` and those seven properties.
The model checker finds 1920 initial states, 5760 generated states and 3840 distinct states.
The depth of that search is 2.
`formal/LeakRelease-broken-type.cfg` violates `TypeOK`.
`formal/LeakRelease-broken-argv.cfg` violates `RejectedItemReleasesArgv`.
`formal/LeakRelease-broken-env.cfg` violates `RejectedItemReleasesEnv`.
`formal/LeakRelease-broken-hand.cfg` violates `AcceptedItemHandsOver`.
`formal/LeakRelease-broken-log.cfg` violates `DigestReleasesLog`.
`formal/LeakRelease-broken-hash.cfg` violates `DigestReleasesHash`.
`formal/LeakRelease-broken-os.cfg` violates `DigestReleasesOsError`.
`formal/LeakRelease-broken-result.cfg` violates `DigestHandsResult`.

`formal/EnvPut.tla` models `EnvMap.put` in `zig/resolve.zig` for two puts.
`DuplicateReleasesSpareKey` says a duplicate key releases the spare key copy.
`DuplicateReleasesReplacedValue` says a duplicate key releases the value it replaces.
`DuplicateKeepsLatest` says a duplicate key stores the latest value.
`formal/EnvPut.cfg` satisfies `TypeOK` and those three properties.
The model checker finds 16 initial states, 48 generated states and 32 distinct states.
The depth of that search is 2.
`formal/EnvPut-broken-type.cfg` violates `TypeOK`.
`formal/EnvPut-broken-key.cfg` violates `DuplicateReleasesSpareKey`.
`formal/EnvPut-broken-value.cfg` violates `DuplicateReleasesReplacedValue`.
`formal/EnvPut-broken-latest.cfg` violates `DuplicateKeepsLatest`.

`formal/ArchiveGzip.tla` models `check` in `zig/cvmfs_archive.zig` for plain and gzip archives.
`GzipRoundTrip` says a gzip of a tar is accepted exactly when that tar is accepted.
`NotGzipRefused` says a `.tar.gz` without the gzip magic is refused.
`TrailingRefused` says a gzip followed by trailing bytes is refused.
`formal/ArchiveGzip.cfg` satisfies `TypeOK`, `GzipRoundTrip`, `NotGzipRefused` and `TrailingRefused`.
The model checker finds 6 initial states, 18 generated states and 12 distinct states.
The depth of that search is 2.
`formal/ArchiveGzip-broken-type.cfg` violates `TypeOK`.
`formal/ArchiveGzip-broken-gzip.cfg` violates `GzipRoundTrip`.
`formal/ArchiveGzip-broken-notgzip.cfg` violates `NotGzipRefused`.
`formal/ArchiveGzip-broken-trailing.cfg` violates `TrailingRefused`.

`formal/Words.tla` models `splitArgs` in `zig/list.zig`.
It also models `Shell.parse` in `zig/completions.zig` and `parseLmodJson` in `zig/exec.zig`.
`PlainTokenKept` says `splitArgs` keeps a plain token as one word.
`ShellNamed` says `Shell.parse` names bash, zsh and fish.
`LmodStatusRead` says `parseLmodJson` reads an Lmod document whose status is true.
`formal/Words.cfg` satisfies `TypeOK`, `PlainTokenKept`, `ShellNamed` and `LmodStatusRead`.
The model checker finds 108 initial states, 324 generated states and 216 distinct states.
The depth of that search is 2.
`formal/Words-broken-type.cfg` violates `TypeOK`.
`formal/Words-broken-split.cfg` violates `PlainTokenKept`.
`formal/Words-broken-shell.cfg` violates `ShellNamed`.
`formal/Words-broken-lmod.cfg` violates `LmodStatusRead`.

`formal/RunLocked.lean` covers `decide`, `identity`, `attestAgrees` and `sameRendering` in `zig/locked.zig`.
`locked_accepts_only_matching` says a locked run proceeds exactly when the plan and the input record agree.
`locked_refuses_difference` says a locked run refuses a plan that differs.
`locked_refuses_input_change` says a locked run refuses an input record that differs.
`unlocked_always_proceeds` says a run without `--locked` is never refused by the lock.
`absent_run_id_adopts_saved` says a locked run without `--run-id` takes the saved run id.
`absent_stamp_adopts_saved` says a locked run without `--log-stamp` takes the saved `log_dir` time.
`given_run_id_stays` and `given_stamp_stays` say `--run-id` and `--log-stamp` keep their given values.
`unlocked_absent_identity_uses_clock` says a run without `--locked` keeps the clock defaults.
`saved_record_must_agree` says a saved input record agrees only with the same record.
`either_worker_rendering_matches` says the live or the dry-run rendering of the plan matches.
`formal/ComparatorChallenges/RunLocked.lean` states the same eleven theorems.
Each of the eleven `formal/RunLocked-broken-*.lean` files changes one definition and keeps one theorem.

`formal/RunLocked.tla` models the same decisions.
It also models the order of the lock check, the gates and the phases.
`ExecutedOnlyWhenAccepted` says a phase starts only after the lock accepted.
`DifferenceIsRefused` says a locked run whose plan differs is refused.
`InputChangeIsRefused` says a locked run whose input record differs is refused.
`RefusalWritesNothing` says a refused lock starts nothing and writes nothing.
`UnlockedIsNotRefused` says a run without `--locked` is not refused by the lock.
`AbsentIdentityIsSaved` says an absent `--run-id` or `--log-stamp` on a locked run comes from the saved plan.
`GivenIdentityIsKept` says a given `--run-id` or `--log-stamp` stays.
`formal/RunLocked.cfg` satisfies `TypeOK` and these seven properties.
The model checker finds 32 initial states, 148 generated states and 116 distinct states.
The depth of that search is 4.
`formal/RunLocked-broken-type.cfg` violates `TypeOK`.
`formal/RunLocked-broken-early.cfg` violates `ExecutedOnlyWhenAccepted`.
`formal/RunLocked-broken-differ.cfg` violates `DifferenceIsRefused`.
`formal/RunLocked-broken-record.cfg` violates `InputChangeIsRefused`.
`formal/RunLocked-broken-write.cfg` violates `RefusalWritesNothing`.
`formal/RunLocked-broken-unlocked.cfg` violates `UnlockedIsNotRefused`.
`formal/RunLocked-broken-clock.cfg` violates `AbsentIdentityIsSaved`.
`formal/RunLocked-broken-given.cfg` violates `GivenIdentityIsKept`.

`formal/ElfCheck.lean` covers `underRoot`, `originRelative`, `interpreterAllowed`, `libraryAllowed`, `inspect` and `ebRootName` in `zig/elf_check.zig`, and `lineSoftwareRoot` in `zig/plan.zig`.
`plain_file_is_ignored` says a file without the ELF magic passes.
`malformed_elf_is_refused` says a truncated or inconsistent ELF image is refused.
`foreign_interpreter_is_refused` says an interpreter outside the allowed roots is refused.
`eessi_interpreter_is_accepted` says an EESSI interpreter with EESSI and install library paths is accepted.
`foreign_library_is_refused` says a library path outside the allowed roots is refused.
`origin_library_is_accepted` says a library path below `$ORIGIN` is accepted.
A `$ORIGIN` path with `..` is that same accepted place when it resolves under an allowed root.
It is a foreign place when it does not.
`sibling_prefix_is_refused` says a prefix that only shares leading characters with an allowed root is refused.
`hyphen_becomes_min` says a hyphen in the module name becomes `MIN` in the `EBROOT` variable.
`plus_becomes_plus` says a plus sign in the module name becomes `PLUS` in the `EBROOT` variable.
`dot_is_dropped` says a dot in the module name is dropped from the `EBROOT` variable.
`software_flag_is_kept` says `--installpath-software` stays the software root when `--installpath` follows it.
`formal/ComparatorChallenges/ElfCheck.lean` states the same eleven theorems.
Each of the eleven `formal/ElfCheck-broken-*.lean` files changes one definition and keeps one theorem.

`formal/ElfCheck.tla` models the same decisions over a pair of installed files.
`PlainFileIsIgnored` says a file without the ELF magic passes.
`MalformedElfIsRefused` says a truncated or inconsistent ELF image is refused.
`ForeignInterpreterIsRefused` says a foreign interpreter is refused.
`EessiInterpreterIsAccepted` says an EESSI interpreter with allowed library paths is accepted.
`ForeignLibraryIsRefused` says a foreign library path is refused.
`OriginLibraryIsAccepted` says a library path below `$ORIGIN` is accepted.
`SiblingPrefixIsRefused` says a sibling prefix is refused.
`formal/ElfCheck.cfg` satisfies `TypeOK` and these seven properties.
The model checker finds 100 initial states, 400 generated states and 300 distinct states.
The depth of that search is 3.
`formal/ElfCheck-broken-type.cfg` violates `TypeOK`.
`formal/ElfCheck-broken-plain.cfg` violates `PlainFileIsIgnored`.
`formal/ElfCheck-broken-malformed.cfg` violates `MalformedElfIsRefused`.
`formal/ElfCheck-broken-foreign-interp.cfg` violates `ForeignInterpreterIsRefused`.
`formal/ElfCheck-broken-eessi-interp.cfg` violates `EessiInterpreterIsAccepted`.
`formal/ElfCheck-broken-foreign-lib.cfg` violates `ForeignLibraryIsRefused`.
`formal/ElfCheck-broken-origin.cfg` violates `OriginLibraryIsAccepted`.
`formal/ElfCheck-broken-sibling.cfg` violates `SiblingPrefixIsRefused`.

`formal/ElfRoots.tla` models `ebRootName` in `zig/elf_check.zig` and `lineSoftwareRoot` in `zig/plan.zig`.
`HyphenBecomesMin` says a hyphen becomes `MIN`.
`PlusBecomesPlus` says a plus sign becomes `PLUS`.
`DotIsDropped` says a dot is dropped.
`SoftwareFlagIsKept` says a line that sets `--installpath-software` keeps that software root.
`formal/ElfRoots.cfg` satisfies `TypeOK` and these four properties.
The model checker finds 60 generated states and 40 distinct states.
`formal/ElfRoots-broken-type.cfg` violates `TypeOK`.
`formal/ElfRoots-broken-hyphen.cfg` violates `HyphenBecomesMin`.
`formal/ElfRoots-broken-plus.cfg` violates `PlusBecomesPlus`.
`formal/ElfRoots-broken-dot.cfg` violates `DotIsDropped`.
`formal/ElfRoots-broken-software.cfg` violates `SoftwareFlagIsKept`.

`formal/ElfMap.lean` covers `walk` and `parse` in `zig/elf_check.zig`.
`inspected_files_leave_no_mapping` says the mapping of each inspected file is released.
`second_interpreter_is_refused` says a second `PT_INTERP` is refused.
`second_dynamic_is_refused` says a second `PT_DYNAMIC` is refused.
`one_of_each_header_is_accepted` says one `PT_INTERP` and one `PT_DYNAMIC` are accepted.
`formal/ComparatorChallenges/ElfMap.lean` states the same four theorems.
Each of the four `formal/ElfMap-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` proves that theorem false.

`formal/ElfMap.tla` models the same mapping release and header counts.
`InspectedFilesLeaveNoMapping` says no mapping stays held after a file is inspected.
`SecondInterpreterIsRefused` says a second `PT_INTERP` is refused.
`SecondDynamicIsRefused` says a second `PT_DYNAMIC` is refused.
`OneOfEachHeaderIsAccepted` says one `PT_INTERP` and one `PT_DYNAMIC` are accepted.
`formal/ElfMap.cfg` satisfies `TypeOK` and these four properties.
The model checker finds 36 initial states, 540 generated states and 360 distinct states.
The depth of that search is 6.
`formal/ElfMap-broken-type.cfg` violates `TypeOK`.
`formal/ElfMap-broken-mapping.cfg` violates `InspectedFilesLeaveNoMapping`.
`formal/ElfMap-broken-interp.cfg` violates `SecondInterpreterIsRefused`.
`formal/ElfMap-broken-dynamic.cfg` violates `SecondDynamicIsRefused`.
`formal/ElfMap-broken-single.cfg` violates `OneOfEachHeaderIsAccepted`.

`formal/StatusDurations.lean` covers `lenientDuration`, `lenientStepDuration`, `stepDuration`, `stepDurationText`, `targetDuration`, `statusTextDurations` and `statusJsonDurations` in `zig/summary.zig` and `cmdStatus` in `zig/eb_pipeline.zig`.
`missing_duration_is_a_dash` says an absent and a null duration are shown as `-`.
`invalid_duration_is_named` says a negative, non-finite, non-number or too large duration is shown as `invalid`.
`known_duration_keeps_its_value` says a duration that fits keeps its value.
`plain_status_has_no_step_lines` says `status` without `--durations` prints no `step` line.
`durations_list_every_step` says `--durations` prints one `step` line for each phase, including a phase with no duration.
`lines_carry_package_durations` says `--lines --durations` ends each unfinished package line with that package's duration.
`compare_refuses_durations` says `--durations` with `--compare` is refused.
`formal/ComparatorChallenges/StatusDurations.lean` states the same seven theorems.
Each of the seven `formal/StatusDurations-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` proves that theorem false.

`formal/StatusDurations.tla` models the same reading and the same output.
`MissingIsDash` says an absent or null duration is shown as `-`.
`InvalidIsNamed` says a negative, non-finite or non-number duration is shown as `invalid`.
`KnownKeepsValue` says a duration that fits keeps its value.
`PlainHasNoSteps` says `status` without `--durations` prints no `step` line and no package duration.
`EveryStepIsListed` says `--durations` prints one `step` line for each phase, in the order the phases were recorded.
`LinesCarryDurations` says `--lines --durations` ends the package line with the package duration.
`CompareRefusesDurations` says `--durations` with `--compare` exits 2 and prints nothing.
`formal/StatusDurations.cfg` satisfies `TypeOK` and these seven properties.
The model checker finds 648 initial states, 1944 generated states and 1296 distinct states.
The depth of that search is 2.
`formal/StatusDurations-broken-type.cfg` violates `TypeOK`.
`formal/StatusDurations-broken-missing.cfg` violates `MissingIsDash`.
`formal/StatusDurations-broken-invalid.cfg` violates `InvalidIsNamed`.
`formal/StatusDurations-broken-known.cfg` violates `KnownKeepsValue`.
`formal/StatusDurations-broken-plain.cfg` violates `PlainHasNoSteps`.
`formal/StatusDurations-broken-steps.cfg` violates `EveryStepIsListed`.
`formal/StatusDurations-broken-lines.cfg` violates `LinesCarryDurations`.
`formal/StatusDurations-broken-compare.cfg` violates `CompareRefusesDurations`.
Each of those seven property configs checks `TypeOK` before its property.

`formal/EnvDiff.lean` covers `secretName`, `hasUserinfo`, `diff`, `setDiff`, `record` and `writeJson` in `zig/env_diff.zig`.
It also covers `runResultToJson` in `zig/run.zig` and `cmdRun` in `zig/eb_pipeline.zig`.
`diff_lists_exactly_the_changed_names` says the diff lists exactly the names whose values changed.
`unchanged_names_are_absent` says a name whose value stays the same is left out, whether or not it is secret.
`plain_changes_keep_both_values` says a plain change keeps its before and after values.
`secret_values_are_withheld` says a secret change keeps its name and neither value.
`plain_result_has_no_env_diff` says `run` without `--env-diff` writes no `env_diff`.
`env_diff_needs_a_live_result` says `--env-diff` needs `--result` and refuses `--dry-run`.
`secretName` in that model marks a name that holds a marker such as `token` or `apikey`.
It also marks a name whose whole segment is `pass`, `key` or `auth`.
`secret_segments_withhold_names` says a name with one of those segments or markers is withheld.
`longer_segments_keep_names` says `author`, `askpass` and `keyboard` keep their values.
It says the same of `SSH_AUTH_SOCK` and `GIT_CONFIG_KEY_0`.
`url_user_part_has_no_end_byte` says quotes, whitespace, `/`, `?` and `#` all stay inside a URL user part.
It also says an `@` counts only after the first `://`.
`formal/ComparatorChallenges/EnvDiff.lean` states and proves the same nine theorems.
Each of the nine `formal/EnvDiff-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` finds that theorem false.

`formal/EnvDiff.tla` models the same changes through the site policy, a phase and the result file.
`ChangedNamesAreListed` says every changed name of the site policy and of the phase is listed.
`UnchangedNamesAreAbsent` says no unchanged name is listed.
`PlainValuesKept` says a plain change without a URL user part keeps its before and after values.
`SecretsWithheld` says a secret change carries neither value.
`PlainResultHasNoDiff` says `run` without `--env-diff` records no changes.
`NeedsLiveResult` says `--env-diff` without `--result`, or with `--dry-run`, is refused.
`SecretName` applies the same rule to the segments of a name.
A recorded change is withheld when `SecretName` marks its name.
It is also withheld when `HasUserinfo` is true for its before or after value.
The value `url` is a URL with `?` inside its user part.
`SecretSegmentsWithhold` says a name with a segment `pass`, `key` or `auth` is marked secret.
It says the same of a name with a marker such as `token`.
`LongerSegmentsKeep` says `author`, `askpass`, `keyboard`, `SSH_AUTH_SOCK` and `GIT_CONFIG_KEY_0` are not marked secret.
`UserinfoWithheld` says quotes, whitespace, `/`, `?` and `#` all stay inside a URL user part.
It also says an `@` counts only after the first `://`.
`UserinfoWithheld` also says a recorded change whose before or after value has a URL user part carries neither value.
`formal/EnvDiff.cfg` satisfies `TypeOK` and these nine properties.
The model checker finds 13824 initial states, 60480 generated states and 44928 distinct states.
The depth of that search is 4.
`formal/EnvDiff-broken-type.cfg` violates `TypeOK`.
`formal/EnvDiff-broken-changed.cfg` violates `ChangedNamesAreListed`.
`formal/EnvDiff-broken-unchanged.cfg` violates `UnchangedNamesAreAbsent`.
`formal/EnvDiff-broken-values.cfg` violates `PlainValuesKept`.
`formal/EnvDiff-broken-secret.cfg` violates `SecretsWithheld`.
`formal/EnvDiff-broken-plain.cfg` violates `PlainResultHasNoDiff`.
`formal/EnvDiff-broken-accepts.cfg` violates `NeedsLiveResult`.
`formal/EnvDiff-broken-segments.cfg` violates `SecretSegmentsWithhold`.
`formal/EnvDiff-broken-longer.cfg` violates `LongerSegmentsKeep`.
`formal/EnvDiff-broken-userinfo.cfg` violates `UserinfoWithheld`.
`formal/EnvDiff-broken-urlentry.cfg` violates `UserinfoWithheld` by recording a URL user part in full.
Each of those ten property configs checks `TypeOK` before its property.

`formal/ComparatorChallenges/CheckOrder.lean` states and proves the six theorems of `formal/CheckOrder.lean`.
`formal/ComparatorChallenges/ResultDuration.lean` states and proves the six theorems of `formal/ResultDuration.lean`.
`formal/ComparatorChallenges/RunDefaultPull.lean` states and proves the five theorems of `formal/RunDefaultPull.lean`.
`formal/ComparatorChallenges/StampType.lean` states and proves the five theorems of `formal/StampType.lean`.
The definitions of those four files are in `formal/ComparatorChallenges/CheckOrderModel.lean`, `formal/ComparatorChallenges/ResultDurationModel.lean`, `formal/ComparatorChallenges/RunDefaultPullModel.lean` and `formal/ComparatorChallenges/StampTypeModel.lean`.

`formal/FuzzSeeds.lean` covers `raw`, `pair`, `checkFile` and `checkDir` in `zig/fuzz_corpus.zig`.
It also covers `gateRuns` in `build.zig`.
`moved_seed_keeps_bytes` says a seed moved from a corpus file into source keeps its bytes.
`moved_seed_is_in_source` says the moved seed is stored in source.
`moved_seeds_keep_their_order` says moved seeds replay in their old order and `pair` frames its two seeds in the order given.
`binary_name_refused` says `checkFile` refuses a binary name.
`binary_content_refused` says `checkFile` refuses binary content.
`other_entry_refused` says `checkFile` returns false for `.other`, an entry other than a regular file.
`plain_file_accepted` says `checkFile` and `checkDir` accept plain-text files under plain names.
`every_run_waits_for_corpus` says no test run starts when a corpus entry is refused.
`formal/ComparatorChallenges/FuzzSeeds.lean` states the same eight theorems with their proofs.
Each of the eight `formal/FuzzSeeds-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` finds that theorem false.

`formal/FuzzSeeds.tla` follows the move of two seeds into source, the scan of one or two corpus entries and the start of two test runs.
The scan stops at the first entry it refuses, as `checkDir` does.
`SeedsKept` says the seeds stored in source are the seeds of the old corpus files.
`OrderKept` says those seeds stay in their old order.
`BinaryNameRefused` says the scan refuses a corpus with a binary name.
`BinaryContentRefused` says the scan refuses a corpus with binary content.
`OtherEntryRefused` says the scan refuses a corpus with an entry other than a regular file.
`EveryRunGated` says a test run starts only after the scan, and only when every corpus entry is plain text.
`formal/FuzzSeeds.cfg` satisfies `TypeOK` and these six properties.
The model checker finds 40 initial states, 148 generated states and 144 distinct states.
The depth of that search is 7.
`formal/FuzzSeeds-broken-type.cfg` violates `TypeOK`.
`formal/FuzzSeeds-broken-bytes.cfg` violates `SeedsKept`.
`formal/FuzzSeeds-broken-order.cfg` violates `OrderKept`.
`formal/FuzzSeeds-broken-name.cfg` violates `BinaryNameRefused`.
`formal/FuzzSeeds-broken-content.cfg` violates `BinaryContentRefused`.
`formal/FuzzSeeds-broken-other.cfg` violates `OtherEntryRefused`.
`formal/FuzzSeeds-broken-gate.cfg` violates `EveryRunGated`.
Each of those six property configs checks `TypeOK` before its property.

`formal/ComparatorChallenges/StatusLines.lean` states the eleven theorems with their proofs of `formal/StatusLines.lean`.
`formal/ComparatorChallenges/StatusLineCount.lean` states the nine theorems with their proofs of `formal/StatusLineCount.lean`.
The definitions of those two files are in `formal/ComparatorChallenges/StatusLinesModel.lean` and `formal/ComparatorChallenges/StatusLineCountModel.lean`.

`formal/DroppedEnv.lean` covers `secretName`, `secretValue`, `dropSecrets`, `droppedValue` and `addChange` in `zig/env_diff.zig`.
It also covers the drop loop of `cmdRunInner` in `zig/eb_pipeline.zig`.
`dropped_secret_is_withheld` says the warning for a dropped variable withholds a value under a secret name and a URL with a user part.
`dropped_plain_value_is_printed` says that warning prints a plain value unchanged.
`dropped_copy_of_a_secret_is_withheld` says a plain variable that repeats the value of a secret one is withheld too.
`warning_agrees_with_env_diff` says the warning shows the same values as the before side of `env_diff` for the same secrets.
`github_prefixes_mark_a_value` says `ghs_`, `ghu_` and `ghr_` mark a value as secret, as `ghp_` does.
`mysql_pwd_is_a_secret_name` says `MYSQL_PWD` is a secret name and its dropped value is withheld.
`pwd_and_oldpwd_stay_plain` says `PWD` and `OLDPWD` are plain names.
`formal/ComparatorChallenges/DroppedEnv.lean` states the same seven theorems with their proofs.
Each of the seven `formal/DroppedEnv-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` finds that theorem false.

`formal/DroppedEnv.tla` follows `run` as it remembers the secret values of two inherited variables and then drops both.
`SecretDroppedWithheld` says a dropped variable with a secret name is withheld.
`PlainDroppedPrinted` says a dropped plain value is printed unchanged.
`CopyOfSecretWithheld` says a copy of a secret value is withheld, also when the copy is dropped first.
`GithubPrefixWithheld` says a dropped value with `ghs_`, `ghu_` or `ghr_` is withheld.
`MysqlPwdWithheld` says a dropped `MYSQL_PWD` is withheld.
`PwdStaysPlain` says a dropped `PWD` with a plain value is printed.
`OneWarningPerDrop` says each dropped variable gets one warning.
`formal/DroppedEnv.cfg` satisfies `TypeOK` and these seven properties.
The model checker finds 400 initial states, 2400 generated states and 2000 distinct states.
The depth of that search is 5.
`formal/DroppedEnv-broken-type.cfg` violates `TypeOK`.
`formal/DroppedEnv-broken-secret.cfg` violates `SecretDroppedWithheld`.
`formal/DroppedEnv-broken-plain.cfg` violates `PlainDroppedPrinted`.
`formal/DroppedEnv-broken-echo.cfg` violates `CopyOfSecretWithheld`.
`formal/DroppedEnv-broken-github.cfg` violates `GithubPrefixWithheld`.
`formal/DroppedEnv-broken-mysql.cfg` violates `MysqlPwdWithheld`.
`formal/DroppedEnv-broken-pwd.cfg` violates `PwdStaysPlain`.
`formal/DroppedEnv-broken-once.cfg` violates `OneWarningPerDrop`.
Each of those seven property configs checks `TypeOK` before its property.

`formal/ComparatorChallenges/StatusCompare.lean` states the eleven theorems of `formal/StatusCompare.lean` with their proofs.
`formal/ComparatorChallenges/WorkerLines.lean` states the nine theorems of `formal/WorkerLines.lean` with their proofs.
The definitions of those two files are in `formal/ComparatorChallenges/StatusCompareModel.lean` and `formal/ComparatorChallenges/WorkerLinesModel.lean`.

`formal/SiteApproval.lean` covers `parse`, `listed` and `check` in `zig/site_approval.zig` and `loadText` in `zig/site.zig`.
It also covers `approveSite`, `loadSiteText`, `runGates` and `cmdRun` in `zig/eb_pipeline.zig`.
Each theorem ranges over three site file contents, six approval lists and three contents that the file can take after it was read.
`approves` and `isMalformed` state the expected answers and call neither `parse` nor `listed`.
`Body` and `Listing` each have a `Decidable` instance for a statement over every constructor, which `decide` needs.
In these theorems a run starts when the approval check lets it pass, and no other error is represented.
`only_approved_bytes_run` says that with `--site-approvals` a run starts only when a well-formed list names the digest of the bytes read.
`approved_bytes_run` says that with `--site-approvals` a run starts whenever a well-formed list names that digest.
`unlisted_bytes_are_refused` says that with `--site-approvals` a well-formed list without that digest, an empty list included, gives the refusal.
`malformed_list_is_a_usage_error` says that with `--site-approvals` a malformed line, before or after an entry, gives the usage error.
`run_uses_the_checked_bytes` says that with `--site-approvals` the pre-start checks and the plan use the bytes that were checked, whichever of the three contents the file takes later.
`later_edits_do_not_change_the_outcome` says that with `--site-approvals` the outcome stays the same for any two of those later contents.
`without_the_flag_nothing_is_checked` says that without `--site-approvals` the run starts, whatever the list says.
`formal/ComparatorChallenges/SiteApproval.lean` states the same seven theorems with their proofs.
Each of the seven `formal/SiteApproval-broken-*.lean` files changes one definition and keeps one theorem.
Lean 4 rejects each of those files because `decide` finds that theorem false.

`formal/SiteApproval.tla` follows `run` as it reads the site file, checks its digest, runs the pre-start checks and computes the plan.
Another writer can replace the file once after it was read.
In these properties a run starts when it reaches the end of the plan step, and the approval check is the only reason to stop.
`OnlyApprovedRuns` says that with `--site-approvals` every byte string the pre-start checks or the plan use has a digest in a well-formed list.
`ApprovedRuns` says that with `--site-approvals` a run whose checked bytes a well-formed list names ends with the run started.
`UnlistedRefused` says that with `--site-approvals` a well-formed list without the digest of the checked bytes ends the run with exit 78.
`MalformedIsUsage` says that with `--site-approvals` a malformed list ends the run with exit 2 before the pre-start checks and the plan.
`SameBytesUsed` says that with `--site-approvals` the pre-start checks and the plan use the bytes that were checked.
`CheckBeforeUse` says that with `--site-approvals` neither the pre-start checks nor the plan use any bytes before the check has passed.
`DefaultUnchecked` says that without `--site-approvals` the run starts and is never stopped by the approval check.
`formal/SiteApproval.cfg` satisfies `TypeOK` and these seven properties.
The model checker finds 48 initial states, 662 generated states and 474 distinct states.
The depth of that search is 6.
`formal/SiteApproval-broken-type.cfg` violates `TypeOK`.
`formal/SiteApproval-broken-unapproved.cfg` violates `OnlyApprovedRuns`.
`formal/SiteApproval-broken-refuse-all.cfg` violates `ApprovedRuns`.
`formal/SiteApproval-broken-no-refusal.cfg` violates `UnlistedRefused`.
`formal/SiteApproval-broken-skip-bad.cfg` violates `MalformedIsUsage`.
`formal/SiteApproval-broken-reread.cfg` violates `SameBytesUsed`.
`formal/SiteApproval-broken-early-gate.cfg` violates `CheckBeforeUse`.
`formal/SiteApproval-broken-always-on.cfg` violates `DefaultUnchecked`.
Each of those seven property configs checks `TypeOK` before its property.

`formal/ComparatorChallenges/LockOpen.lean` states the twenty theorems of `formal/LockOpen.lean` with their proofs.
The definitions of that file are in `formal/ComparatorChallenges/LockOpenModel.lean`.

`formal/ComparatorChallenges/WorkerStatus.lean` states the fourteen theorems of `formal/WorkerStatus.lean` with their proofs.
The definitions of that file are in `formal/ComparatorChallenges/WorkerStatusModel.lean`.

`formal/ComparatorChallenges/RunPull.lean` states the seventeen theorems of `formal/RunPull.lean` with their proofs.
The definitions of that file are in `formal/ComparatorChallenges/RunPullModel.lean`.

`formal/ComparatorChallenges/SummaryRange.lean` states the ten theorems of `formal/SummaryRange.lean` with their proofs.
The definitions of that file are in `formal/ComparatorChallenges/SummaryRangeModel.lean`.
Its six theorems on `durationFits` repeat those of `formal/ResultDuration.lean`, because `fromResult` in `zig/metrics.zig` calls the same `durationFits` in `zig/summary.zig`.

`formal/ComparatorChallenges/LeanInstall.lean` states the four theorems of `formal/LeanInstall.lean` with their proofs.
The definitions of that file are in `formal/ComparatorChallenges/LeanInstallModel.lean`.

`formal/ComparatorChallenges/ModuleExecLocate.lean` states the first 21 of the 42 theorems of `formal/ModuleExec.lean` with their proofs.
Those 21 theorems are about `choose`, `locate`, `setupCommand` and `startsShell`.
All definitions of that file are in `formal/ComparatorChallenges/ModuleExecModel.lean`.

`formal/ComparatorChallenges/ModuleExecRun.lean` states the other 21 theorems of `formal/ModuleExec.lean` with their proofs.
Those 21 theorems are about `phaseNext`, `afterLocate`, `mayExec`, `runner`, `applier`, `shellRequested`, `eessiLmodRepo`, `eessiModulePathRepo`, `modulecmdOf`, `assignedCommandReady` and `setupCommand`.
`ModuleExecRun.lean` imports the same definitions, and `ModuleExecRun.json` names the same solution module `ModuleExec`.
Together the two challenges cover all 42 theorems of `formal/ModuleExec.lean`.

`formal/ComparatorChallenges/ResumePreviewSetup.lean` states the first 16 of the 32 theorems of `formal/ResumePreview.lean` with their proofs.
Those 16 theorems are about `mode`, `evaluatesPrior`, `startsBuild`, `previewWord`, `logStampDir`, `scopeLogDir`, `plannerShardDir`, `requestedOomRuns`, `quotaRequiresJobId` and `codeNat`.
All definitions of that file are in `formal/ComparatorChallenges/ResumePreviewModel.lean`.

`formal/ComparatorChallenges/ResumePreviewOutcome.lean` states the other 16 theorems of `formal/ResumePreview.lean` with their proofs.
Those 16 theorems are about the Lean 4 functions `outcome`, `previewEvery`, `freshEvery`, `liveEvery`, `plainEvery`, `codeNat` and `countWord`.
`ResumePreviewOutcome.lean` imports the same definitions, and `ResumePreviewOutcome.json` names the same solution module `ResumePreview`.
Together the two challenges cover all 32 theorems of `formal/ResumePreview.lean`.

`formal/ComparatorChallenges/IntegrationSmokeSetup.lean` states the first 16 of the 30 theorems of `formal/IntegrationSmoke.lean` with their proofs.
Those 16 theorems are about the Lean 4 functions `mayFollow`, `installAllowed`, `reexecFollows` and `reuseAllowed`.
All definitions of that file are in `formal/ComparatorChallenges/IntegrationSmokeModel.lean`.

`formal/ComparatorChallenges/IntegrationSmokeChecks.lean` states the other 14 theorems of `formal/IntegrationSmoke.lean` with their proofs.
Those 14 theorems are about the Lean 4 functions `checksumFor`, `shardAccepted`, `stubRecorded`, `stubTrace`, `machineName`, `workDir` and `absolutePath`.
`IntegrationSmokeChecks.lean` imports the same definitions, and `IntegrationSmokeChecks.json` names the same solution module `IntegrationSmoke`.
Together the two challenges cover all 30 theorems of `formal/IntegrationSmoke.lean`.

`formal/ChallengeDiscovery.lean` has seven theorems over Lean 4 definitions written after `challengeJson`, `challengeLean`, `challengePaths`, `requireConfigs` and `main` in `formal/comparator_check.zig`.
Each theorem checks fixed sample values with `decide`.
The functions `discover` and `runAll` in the following lines are Lean 4 definitions in `formal/ComparatorChallenges/ChallengeDiscoveryModel.lean`.
Each directory entry has a number and a kind, the number orders entries as file names do, and a JSON entry names the challenge module with the same number.
The model leaves out the contents of the JSON files, the choice between Comparator and the fallback, and failed builds.
`every_json_found` states that `discover` returns all three JSON entries of a sample directory.
`other_entries_skipped` states that `discover` skips a hidden JSON entry, a subdirectory, an unrelated entry and a vocabulary entry, and returns the one JSON entry beside them.
`found_in_name_order` states that `discover` returns the same result for two orderings of three entries, and returns those entries in ascending order for a third ordering.
`empty_set_refused` states that `discover` refuses an empty directory and a sample directory without a JSON entry.
`unnamed_challenge_refused` states that `discover` refuses a sample directory with a challenge module that no JSON entry names, and accepts it when that entry is a vocabulary module.
`checked_equals_found` states that `runAll` checks each of the three JSON entries of the sample directory once, in ascending order.
`build_before_check` states that `runAll` builds and then checks each of two entries in turn, and every check in the run over the sample directory follows a build of the same entry.
All definitions of `formal/ChallengeDiscovery.lean` are in `formal/ComparatorChallenges/ChallengeDiscoveryModel.lean`.
`formal/ComparatorChallenges/ChallengeDiscovery.lean` states the same seven theorems with their proofs.

`formal/ChallengeDiscovery-broken-every-json.lean` keeps `every_json_found` with a model that keeps only the first entry it finds.
`formal/ChallengeDiscovery-broken-others.lean` keeps `other_entries_skipped` with a model that accepts a hidden JSON entry.
`formal/ChallengeDiscovery-broken-order.lean` keeps `found_in_name_order` with a model that puts each entry in front without sorting.
`formal/ChallengeDiscovery-broken-empty.lean` keeps `empty_set_refused` with a model that accepts an empty result.
`formal/ChallengeDiscovery-broken-unnamed.lean` keeps `unnamed_challenge_refused` with a model that ignores challenge modules.
`formal/ChallengeDiscovery-broken-checked.lean` keeps `checked_equals_found` with a model that stops after the first entry.
`formal/ChallengeDiscovery-broken-build.lean` keeps `build_before_check` with a model that checks each entry before building it.
Lean 4 rejects each of those seven files because `decide` finds its theorem false.

`formal/ChallengeDiscovery.tla` is the Temporal Logic of Actions model of one run of the checker over a directory of three entries.
Each entry is a JSON file, a JSON file with its challenge module, a challenge module without a JSON file, or an unrelated file, which gives 64 directories.
The run scans the entries and validates what it found.
When validation accepts the directory, the run then builds and checks each entry found.
A directory is valid when it has at least one JSON entry and no challenge module without one.
`EveryChallengeFound` states that once the scan is over, every JSON entry on disk is among the entries found.
`OnlyChallengesFound` states that every entry found is a JSON entry on disk.
`EmptyRefused` states that once the scan is over, a directory without a JSON entry is refused.
`OrphanRefused` states that once the scan is over, a directory with a challenge module that no JSON entry names is refused.
`CheckedEqualsDisk` states that every checked entry is a JSON entry on disk, a valid directory is not refused once the scan is over, and a finished run has checked exactly the JSON entries on disk.
`BuiltBeforeCheck` states that the entry about to be checked is already built, and so is every checked entry.
`formal/ChallengeDiscovery.cfg` satisfies `TypeOK`, `EveryChallengeFound`, `OnlyChallengesFound`, `EmptyRefused`, `OrphanRefused`, `CheckedEqualsDisk` and `BuiltBeforeCheck`.
The model checker finds 64 initial states, 578 generated states and 478 distinct states.
The depth of that search is 12.
`formal/ChallengeDiscovery-broken-found.cfg` sets `FindAll` false and violates `EveryChallengeFound`.
`formal/ChallengeDiscovery-broken-others.cfg` sets `SkipOthers` false and violates `OnlyChallengesFound`.
`formal/ChallengeDiscovery-broken-empty.cfg` sets `RefuseEmpty` false and violates `EmptyRefused`.
`formal/ChallengeDiscovery-broken-orphan.cfg` sets `NeedConfig` false and violates `OrphanRefused`.
`formal/ChallengeDiscovery-broken-checked.cfg` sets `CheckAll` false and violates `CheckedEqualsDisk`.
`formal/ChallengeDiscovery-broken-build.cfg` sets `BuildFirst` false and violates `BuiltBeforeCheck`.
`formal/ChallengeDiscovery-broken-type.cfg` sets `LoseType` true and violates `TypeOK`.
Each of those six property configs checks `TypeOK` before its property.

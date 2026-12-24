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

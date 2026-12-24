---- MODULE WorkerStatus ----
\* Models wraps, Watch.poll and Watch.reminderDue in zig/worker_status.zig,
\* and Scope.launchRouted in zig/resolve.zig.
\* The model checker counts whole minutes on the monotonic clock.
EXTENDS Naturals

CONSTANTS LaunchLocal, NoReminder, EarlyReminder, RemindStarted, RemindUnqueued, HideQueued, HideStarted, RelayLocal, RemindOnStart

VARIABLES slurm, live, launch, seen, now, queuedAt, nextReminder, reminded, console

vars == <<slurm, live, launch, seen, now, queuedAt, nextReminder, reminded, console>>

Init ==
  /\ slurm \in BOOLEAN
  /\ live \in BOOLEAN
  /\ launch = "pending"
  /\ seen = "none"
  /\ now = 0
  /\ queuedAt = 0
  /\ nextReminder = 0
  /\ reminded = 0
  /\ console = "silent"

Launch ==
  /\ launch = "pending"
  /\ launch' = IF (slurm \/ LaunchLocal) /\ live THEN "shown" ELSE "silent"
  /\ UNCHANGED <<slurm, live, seen, now, queuedAt, nextReminder, reminded, console>>

Queue ==
  /\ launch # "pending"
  /\ seen = "none"
  /\ seen' = "queued"
  /\ queuedAt' = now
  /\ nextReminder' = now + 15
  /\ console' = IF slurm /\ ~HideQueued THEN "queued" ELSE IF ~slurm /\ RelayLocal THEN "queued" ELSE console
  /\ UNCHANGED <<slurm, live, launch, now, reminded>>

Start ==
  /\ launch # "pending"
  /\ seen # "started"
  /\ seen' = "started"
  /\ reminded' = IF RemindOnStart THEN reminded + 1 ELSE reminded
  /\ console' = IF slurm /\ ~HideStarted THEN "started" ELSE IF ~slurm /\ RelayLocal THEN "started" ELSE console
  /\ UNCHANGED <<slurm, live, launch, now, queuedAt, nextReminder>>

Due(at) ==
  /\ at >= nextReminder
  /\ ~NoReminder
  /\ \/ seen = "queued"
     \/ (seen = "started" /\ RemindStarted)
     \/ (seen = "none" /\ RemindUnqueued)

Early(at) ==
  /\ EarlyReminder
  /\ ~NoReminder
  /\ seen = "queued"
  /\ at >= queuedAt
  /\ at < queuedAt + 15

Tick ==
  /\ launch # "pending"
  /\ now < 30
  /\ now' = now + 1
  /\ LET at == now'
         fire == Due(at) \/ Early(at)
     IN /\ reminded' = IF fire THEN reminded + 1 ELSE reminded
        /\ nextReminder' = IF fire THEN at + IF EarlyReminder THEN 5 ELSE 15 ELSE nextReminder
  /\ UNCHANGED <<slurm, live, launch, seen, queuedAt, console>>

Done ==
  /\ now = 30
  /\ UNCHANGED vars

Next == Launch \/ Queue \/ Start \/ Tick \/ Done

Spec == Init /\ [][Next]_vars

LaunchLineOnlyForLiveSlurm ==
  launch # "pending" => (launch = "shown" <=> (slurm /\ live))

ReminderRepeatsQueuedAllocation ==
  (seen = "queued" /\ now >= queuedAt + 15) => reminded > 0

ReminderWaitsFifteenMinutes ==
  (seen = "queued" /\ now < queuedAt + 15) => reminded = 0

StartedWorkerEndsReminders ==
  [][seen = "started" => reminded' = reminded]_vars

UnqueuedAllocationHasNoReminder ==
  seen = "none" => reminded = 0

QueuedAllocationIsReported ==
  (slurm /\ seen = "queued") => console = "queued"

StartedWorkerIsReported ==
  (slurm /\ seen = "started") => console = "started"

LocalRunKeepsItsConsole ==
  ~slurm => console = "silent"

ScanBeforeReminder ==
  [][(seen # "started" /\ seen' = "started") => reminded' = reminded]_vars

====

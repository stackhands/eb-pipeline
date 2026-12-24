/-
  Data invariants for wraps, Watch.poll and Watch.reminderDue in zig/worker_status.zig,
  and for Scope.launchRouted in zig/resolve.zig.
  The Lean definition launchLine models wraps.
-/

def launchLine (slurm live : Bool) : Bool :=
  slurm && live

theorem launch_line_only_for_live_slurm (slurm live : Bool) :
    launchLine slurm live = (slurm && live) := by
  cases slurm <;> cases live <;> decide

inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (seen : Seen) (waited due : Bool) : Bool :=
  match seen with
  | Seen.queued => waited && due
  | _ => false

theorem reminder_repeats_a_queued_allocation :
    reminderDue Seen.queued true true = true := by
  decide

theorem reminder_waits_fifteen_minutes :
    reminderDue Seen.queued false true = false := by
  decide

theorem started_worker_ends_reminders (waited due : Bool) :
    reminderDue Seen.started waited due = false := by
  cases waited <;> cases due <;> decide

theorem unqueued_allocation_has_no_reminder (waited due : Bool) :
    reminderDue Seen.none waited due = false := by
  cases waited <;> cases due <;> decide

inductive Console where
  | silent
  | queued
  | started
  deriving DecidableEq, Repr

def relay (slurm : Bool) (event : Seen) : Console :=
  if !slurm then Console.silent
  else match event with
    | Seen.none => Console.silent
    | Seen.queued => Console.queued
    | Seen.started => Console.started

theorem queued_allocation_is_reported :
    relay true Seen.queued = Console.queued := by
  decide

theorem started_worker_is_reported :
    relay true Seen.started = Console.started := by
  decide

theorem local_run_keeps_its_console (event : Seen) :
    relay false event = Console.silent := by
  cases event <;> decide

/- Whole minutes on the monotonic clock, matching remind_every in zig/worker_status.zig. -/

def nsPerMin : Nat := 60000000000

def remindEvery : Nat := 15 * nsPerMin

def wholeMinutes (now queuedAt : Nat) : Nat :=
  (now - queuedAt) / nsPerMin

def reminderMinutes (seen : Seen) (now queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ now then some (wholeMinutes now queuedAt) else none
  | _ => none

theorem reminder_interval_is_fifteen_minutes :
    remindEvery = 15 * nsPerMin := by
  decide

theorem first_reminder_reports_fifteen_minutes :
    reminderMinutes Seen.queued (1 + remindEvery) 1 (1 + remindEvery) = some 15 := by
  decide

theorem reminder_is_quiet_before_fifteen_minutes :
    reminderMinutes Seen.queued remindEvery 1 (1 + remindEvery) = none := by
  decide

theorem second_reminder_reports_thirty_minutes :
    reminderMinutes Seen.queued (2 + remindEvery) 1 (1 + 2 * remindEvery) = none ∧
      reminderMinutes Seen.queued (1 + 2 * remindEvery) 1 (1 + 2 * remindEvery) = some 30 := by
  decide

/- Watch.poll reads the log before it asks whether a reminder is due. -/

def pollReminder (before : Seen) (sawStart : Bool) (now queuedAt next : Nat) : Option Nat :=
  let after := if sawStart then Seen.started else before
  reminderMinutes after now queuedAt next

theorem scan_before_reminder :
    pollReminder Seen.queued true (1 + remindEvery) 1 (1 + remindEvery) = none := by
  decide

theorem queued_reminder_survives_a_scan_without_a_start :
    pollReminder Seen.queued false (1 + remindEvery) 1 (1 + remindEvery) = some 15 := by
  decide

/-
  Data invariants for wraps, Watch.poll and Watch.reminderDue in zig/worker_status.zig,
  and for Scope.launchRouted in zig/resolve.zig.
  The Lean definition launchLine models wraps.
-/

def launchLine (slurm live : Bool) : Bool :=
  slurm && live

inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (seen : Seen) (waited due : Bool) : Bool :=
  match seen with
  | Seen.queued => waited && due
  | _ => false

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

/- Whole minutes on the monotonic clock, matching remind_every in zig/worker_status.zig. -/

def nsPerMin : Nat := 60000000000

def remindEvery : Nat := 15 * nsPerMin

def wholeMinutes (now queuedAt : Nat) : Nat :=
  (now - queuedAt) / nsPerMin

def reminderMinutes (seen : Seen) (now queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ now then some (wholeMinutes now queuedAt) else none
  | _ => none

/- Watch.poll reads the log before it asks whether a reminder is due. -/

def pollReminder (before : Seen) (sawStart : Bool) (now queuedAt next : Nat) : Option Nat :=
  let after := if sawStart then Seen.started else before
  reminderMinutes after now queuedAt next

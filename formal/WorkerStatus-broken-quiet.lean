inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def nsPerMin : Nat := 60000000000

def wholeMinutes (now queuedAt : Nat) : Nat :=
  (now - queuedAt) / nsPerMin

def reminderMinutes (seen : Seen) (now queuedAt _next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => some (wholeMinutes now queuedAt)
  | _ => none

def remindEvery : Nat := 15 * nsPerMin

theorem reminder_is_quiet_before_fifteen_minutes :
    reminderMinutes Seen.queued remindEvery 1 (1 + remindEvery) = none := by
  decide

inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderMinutes (seen : Seen) (_now _queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ _now then some 14 else none
  | _ => none

def remindEvery : Nat := 15 * 60000000000

theorem first_reminder_reports_fifteen_minutes :
    reminderMinutes Seen.queued (1 + remindEvery) 1 (1 + remindEvery) = some 15 := by
  decide

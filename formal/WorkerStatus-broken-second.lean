inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderMinutes (seen : Seen) (now _queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ now then some 15 else none
  | _ => none

def remindEvery : Nat := 15 * 60000000000

theorem second_reminder_reports_thirty_minutes :
    reminderMinutes Seen.queued (2 + remindEvery) 1 (1 + 2 * remindEvery) = none ∧
      reminderMinutes Seen.queued (1 + 2 * remindEvery) 1 (1 + 2 * remindEvery) = some 30 := by
  decide

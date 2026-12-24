inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderMinutes (seen : Seen) (now queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ now then some ((now - queuedAt) / 60000000000) else none
  | _ => none

def pollReminder (_before : Seen) (_sawStart : Bool) (now queuedAt next : Nat) : Option Nat :=
  reminderMinutes Seen.started now queuedAt next

def remindEvery : Nat := 15 * 60000000000

theorem queued_reminder_survives_a_scan_without_a_start :
    pollReminder Seen.queued false (1 + remindEvery) 1 (1 + remindEvery) = some 15 := by
  decide

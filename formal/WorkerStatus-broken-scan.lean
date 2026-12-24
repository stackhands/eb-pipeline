inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def wholeMinutes (now queuedAt : Nat) : Nat :=
  (now - queuedAt) / 60000000000

def reminderMinutes (seen : Seen) (now queuedAt next : Nat) : Option Nat :=
  match seen with
  | Seen.queued => if next ≤ now then some (wholeMinutes now queuedAt) else none
  | _ => none

def pollReminder (before : Seen) (_sawStart : Bool) (now queuedAt next : Nat) : Option Nat :=
  reminderMinutes before now queuedAt next

def remindEvery : Nat := 15 * 60000000000

theorem scan_before_reminder :
    pollReminder Seen.queued true (1 + remindEvery) 1 (1 + remindEvery) = none := by
  decide

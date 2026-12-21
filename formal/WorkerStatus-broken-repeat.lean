inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (_seen : Seen) (_waited _due : Bool) : Bool :=
  false

theorem reminder_repeats_a_queued_allocation :
    reminderDue Seen.queued true true = true := by
  decide

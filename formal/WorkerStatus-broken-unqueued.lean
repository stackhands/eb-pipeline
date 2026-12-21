inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (seen : Seen) (waited due : Bool) : Bool :=
  match seen with
  | Seen.started => false
  | _ => waited && due

theorem unqueued_allocation_has_no_reminder (waited due : Bool) :
    reminderDue Seen.none waited due = false := by
  cases waited <;> cases due <;> decide

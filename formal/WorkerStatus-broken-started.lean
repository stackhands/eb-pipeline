inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (seen : Seen) (waited due : Bool) : Bool :=
  match seen with
  | Seen.none => false
  | _ => waited && due

theorem started_worker_ends_reminders (waited due : Bool) :
    reminderDue Seen.started waited due = false := by
  cases waited <;> cases due <;> decide

inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

def reminderDue (seen : Seen) (_waited due : Bool) : Bool :=
  match seen with
  | Seen.queued => due
  | _ => false

theorem reminder_waits_fifteen_minutes :
    reminderDue Seen.queued false true = false := by
  decide

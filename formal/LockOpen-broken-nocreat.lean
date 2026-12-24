inductive Outcome where
  | taken
  | missing
  deriving DecidableEq, Repr

def openAbsent (_creat : Bool) : Outcome :=
  Outcome.taken

theorem absent_without_creat_is_not_taken :
    openAbsent false = Outcome.missing := by
  decide

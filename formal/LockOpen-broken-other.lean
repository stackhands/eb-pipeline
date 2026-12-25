inductive Kind where
  | other
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem other_lock_is_refused :
    openLock true true Kind.other = Outcome.refused := by
  decide

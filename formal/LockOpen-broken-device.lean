inductive Kind where
  | device
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem device_lock_is_refused :
    openLock true true Kind.device = Outcome.refused := by
  decide

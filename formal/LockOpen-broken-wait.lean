inductive Kind where
  | fifo
  deriving DecidableEq, Repr

inductive Outcome where
  | waiting
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.waiting

theorem fifo_lock_returns :
    openLock true true Kind.fifo ≠ Outcome.waiting := by
  decide

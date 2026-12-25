inductive Kind where
  | fifo
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  | waiting
  deriving DecidableEq, Repr

def openLock (nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  if nonblock then Outcome.taken else Outcome.waiting

theorem idle_fifo_is_refused :
    openLock true false Kind.fifo = Outcome.refused := by
  decide

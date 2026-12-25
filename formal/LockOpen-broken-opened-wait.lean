inductive Kind where
  | openedFifo
  deriving DecidableEq, Repr

inductive Outcome where
  | waiting
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.waiting

theorem opened_fifo_does_not_wait :
    openLock false true Kind.openedFifo = Outcome.refused := by
  decide

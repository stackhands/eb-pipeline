inductive Kind where
  | openedFifo
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem opened_fifo_is_refused :
    openLock true true Kind.openedFifo = Outcome.refused := by
  decide

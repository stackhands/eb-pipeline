inductive Kind where
  | socket
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem socket_lock_is_refused :
    openLock true true Kind.socket = Outcome.refused := by
  decide

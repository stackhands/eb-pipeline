inductive Kind where
  | socket
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem socket_refused_without_type_check :
    openLock true false Kind.socket = Outcome.refused := by
  decide

inductive Kind where
  | absent
  | regular
  | fifo
  | other
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  | waiting
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (k : Kind) : Outcome :=
  match k with
  | Kind.absent => Outcome.taken
  | Kind.regular => Outcome.refused
  | Kind.fifo => Outcome.refused
  | Kind.other => Outcome.refused

theorem regular_lock_is_taken :
    openLock true true Kind.regular = Outcome.taken := by
  decide

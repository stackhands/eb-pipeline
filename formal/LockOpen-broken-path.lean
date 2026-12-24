inductive Kind where
  | regular
  | fifo
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | pathOnly
  deriving DecidableEq, Repr

def pathOpen (_k : Kind) : Outcome :=
  Outcome.taken

theorem path_open_is_not_a_lock :
    pathOpen Kind.regular = Outcome.pathOnly ∧ pathOpen Kind.fifo = Outcome.pathOnly := by
  decide

inductive Kind where
  | fifo
  | openedFifo
  deriving DecidableEq, Repr

inductive Join where
  | joined
  | leftAlone
  deriving DecidableEq, Repr

def classifyJoins (_pathClassifies : Bool) (k : Kind) : Join :=
  match k with
  | Kind.fifo => Join.joined
  | Kind.openedFifo => Join.joined

theorem classify_leaves_fifo_peer :
    classifyJoins true Kind.fifo = Join.leftAlone ∧ classifyJoins true Kind.openedFifo = Join.leftAlone := by
  decide

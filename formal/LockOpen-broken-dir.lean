inductive Kind where
  | dir
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | isDir
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem directory_lock_is_dir :
    openLock true true Kind.dir = Outcome.isDir := by
  decide

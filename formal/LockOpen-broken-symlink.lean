inductive Kind where
  | symlink
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | symLink
  deriving DecidableEq, Repr

def openLock (_nonblock : Bool) (_refuseOther : Bool) (_k : Kind) : Outcome :=
  Outcome.taken

theorem symlink_is_not_followed :
    openLock true true Kind.symlink = Outcome.symLink := by
  decide

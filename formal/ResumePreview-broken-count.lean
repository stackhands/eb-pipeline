inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.preview
  else if dry then Mode.freshDry
  else Mode.live

def previewWord (skipped : Bool) : String :=
  if skipped then "skip" else "rebuild"

def countWord (units : List Bool) (want : Bool) : Nat :=
  (units.filter (· == want)).length

theorem two_units_partition :
    countWord [true, false] true = 1 ∧
      countWord [true, false] false = 1 ∧
        countWord [true, false] true + countWord [true, false] false = 3 := by
  decide

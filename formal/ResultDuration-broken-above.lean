def countedLimit : Int := 18446744073709551616

def durationFitsAbove (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ (secs < limit ∨ secs = limit + 1))

theorem duration_refuses_at_limit :
    durationFitsAbove true (countedLimit + 1) countedLimit = false := by
  decide

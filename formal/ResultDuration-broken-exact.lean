def countedLimit : Int := 18446744073709551616

def durationFitsAbove (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ (secs < limit ∨ secs = limit + 1))

theorem durationFits_exact :
    durationFitsAbove true (countedLimit + 1) countedLimit = true ↔
      true = true ∧ 0 ≤ countedLimit + 1 ∧ countedLimit + 1 < countedLimit := by
  decide

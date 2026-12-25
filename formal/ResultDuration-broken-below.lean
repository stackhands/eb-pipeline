def countedLimit : Int := 18446744073709551616

def durationFitsDropMax (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ secs < limit - 1)

theorem duration_accepts_zero_and_below_limit :
    durationFitsDropMax true 0 countedLimit = true ∧
      durationFitsDropMax true (countedLimit - 1) countedLimit = true := by
  decide

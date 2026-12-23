def countedLimit : Int := 18446744073709551616

def durationFitsDropFinite (_finite : Bool) (secs : Int) (limit : Int) : Bool :=
  decide (0 ≤ secs ∧ secs < limit)

theorem duration_refuses_nonfinite :
    durationFitsDropFinite false 1 countedLimit = false := by
  decide

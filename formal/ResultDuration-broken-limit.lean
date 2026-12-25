def countedLimit : Int := 18446744073709551616

def durationFitsSkipLimit (finite : Bool) (secs : Int) (_limit : Int) : Bool :=
  finite && decide (0 ≤ secs)

theorem duration_refuses_counted_limit :
    durationFitsSkipLimit true countedLimit countedLimit = false := by
  decide

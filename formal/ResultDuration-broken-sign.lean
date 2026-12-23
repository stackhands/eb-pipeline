def countedLimit : Int := 18446744073709551616

def durationFitsDropSign (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (secs < limit)

theorem duration_refuses_negative :
    durationFitsDropSign true (-1) countedLimit = false := by
  decide

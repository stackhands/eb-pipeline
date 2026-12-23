def durationFitsDropSign (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (secs < limit)

theorem negative_second_is_refused :
    durationFitsDropSign true (-1) 100 = false := by
  decide

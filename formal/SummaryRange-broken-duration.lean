def durationFitsBroken (_finite : Bool) (secs : Int) (limit : Int) : Bool :=
  decide (0 ≤ secs ∧ secs < limit)

theorem nonfinite_one_second_is_refused :
    durationFitsBroken false 1 100 = false := by
  decide

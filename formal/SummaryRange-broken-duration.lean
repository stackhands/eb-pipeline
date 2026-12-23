/-
  Broken durationFits for zig/summary.zig.
  The finite flag is ignored, so a non-finite one-second value is accepted.
  This theorem is expected to fail.
-/

def durationFitsBroken (_finite : Bool) (secs : Int) (limit : Int) : Bool :=
  decide (0 ≤ secs ∧ secs < limit)

theorem nonfinite_one_second_is_refused :
    durationFitsBroken false 1 100 = false := by
  decide

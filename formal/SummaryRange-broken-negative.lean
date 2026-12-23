/-
  Broken durationFits for zig/summary.zig.
  A negative duration under the limit is accepted.
  This theorem is expected to fail.
-/

def durationFitsDropSign (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (secs < limit)

theorem negative_second_is_refused :
    durationFitsDropSign true (-1) 100 = false := by
  decide

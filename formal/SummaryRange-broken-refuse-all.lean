/-
  Broken durationFits for zig/summary.zig.
  Every duration is refused, so a zero-second value is refused.
  This theorem is expected to fail.
-/

def durationFitsRefuseAll (_finite : Bool) (_secs : Int) (_limit : Int) : Bool :=
  false

theorem zero_second_is_accepted :
    durationFitsRefuseAll true 0 100 = true := by
  decide

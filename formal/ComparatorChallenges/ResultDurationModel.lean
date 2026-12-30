/-
  Data invariants for fromResult in zig/metrics.zig.
-/

def countedLimit : Int := 18446744073709551616

def durationFits (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ secs < limit)

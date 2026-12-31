/-
  Data invariants for fitI32 and durationFits in zig/summary.zig.
-/

def i32Min : Int := -2147483648
def i32Max : Int := 2147483647

def fitI32 (n : Int) : Bool :=
  decide (i32Min ≤ n ∧ n ≤ i32Max)

def countedLimit : Int := 18446744073709551616

def durationFits (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ secs < limit)

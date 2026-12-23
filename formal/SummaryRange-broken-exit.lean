/-
  Broken fitI32 for zig/summary.zig.
  An unsigned 32-bit bound accepts 2147483648.
  This theorem is expected to fail.
-/

def i32Max : Int := 2147483647

def fitI32Unsigned (n : Int) : Bool :=
  decide (0 ≤ n ∧ n ≤ 4294967295)

theorem unsigned_refuses_past_signed_max :
    fitI32Unsigned (i32Max + 1) = false := by
  decide

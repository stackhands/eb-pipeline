def i32Max : Int := 2147483647

def fitI32Unsigned (n : Int) : Bool :=
  decide (0 ≤ n ∧ n ≤ 4294967295)

theorem unsigned_refuses_past_signed_max :
    fitI32Unsigned (i32Max + 1) = false := by
  decide

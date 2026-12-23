/-
  Broken fitI32 for zig/summary.zig.
  This bound accepts 9223372036854775808.
  This theorem is expected to fail.
-/

def fitI32Wider (n : Int) : Bool :=
  decide (-9223372036854775808 ≤ n ∧ n ≤ 9223372036854775808)

theorem wider_refuses_past_i64 :
    fitI32Wider 9223372036854775808 = false := by
  decide

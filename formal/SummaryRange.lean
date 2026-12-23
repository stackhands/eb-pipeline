/-
  Data invariants for fitI32 and durationFits in zig/summary.zig.
-/

def i32Min : Int := -2147483648
def i32Max : Int := 2147483647

def fitI32 (n : Int) : Bool :=
  decide (i32Min ≤ n ∧ n ≤ i32Max)

theorem fitI32_accepts_bounds :
    fitI32 i32Min = true ∧ fitI32 i32Max = true := by
  decide

theorem fitI32_refuses_outside :
    fitI32 (i32Min - 1) = false ∧ fitI32 (i32Max + 1) = false := by
  decide

theorem fitI32_refuses_wider_than_i64 :
    fitI32 9223372036854775808 = false := by
  decide

theorem fitI32_exact (n : Int) :
    fitI32 n = true ↔ i32Min ≤ n ∧ n ≤ i32Max := by
  simp [fitI32]

/-- The counted limit in zig/summary.zig is 2^64. -/
def countedLimit : Int := 18446744073709551616

def durationFits (finite : Bool) (secs : Int) (limit : Int) : Bool :=
  finite && decide (0 ≤ secs ∧ secs < limit)

theorem duration_refuses_nonfinite (secs limit : Int) :
    durationFits false secs limit = false := by
  simp [durationFits]

theorem duration_refuses_negative (secs limit : Int) (h : secs < 0) :
    durationFits true secs limit = false := by
  simp [durationFits]
  omega

theorem duration_refuses_at_limit (secs limit : Int) (h : limit ≤ secs) :
    durationFits true secs limit = false := by
  simp [durationFits]
  omega

theorem duration_refuses_counted_limit :
    durationFits true countedLimit countedLimit = false := by
  decide

theorem durationFits_exact (finite : Bool) (secs limit : Int) :
    durationFits finite secs limit = true ↔ finite = true ∧ 0 ≤ secs ∧ secs < limit := by
  simp [durationFits]

theorem duration_accepts_zero_and_below_limit :
    durationFits true 0 countedLimit = true ∧ durationFits true (countedLimit - 1) countedLimit = true := by
  decide

/-
  Data invariants for fromResult in zig/metrics.zig.
-/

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

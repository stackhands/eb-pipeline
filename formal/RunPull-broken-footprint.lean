def u64Max : Nat := 2 ^ 64 - 1

def satAdd (a b : Nat) : Nat :=
  if a + b ≤ u64Max then a + b else u64Max

def satMul (a b : Nat) : Nat :=
  if a * b ≤ u64Max then a * b else u64Max

structure PulledFoot where
  footprint : Option Nat
  missing : Nat

def pullFootprints (parts : List (Option Nat)) : PulledFoot :=
  parts.foldl (fun acc part =>
    match part, acc.footprint with
    | some f, none => { footprint := some f, missing := 0 }
    | some f, some g => { footprint := some (max f g), missing := 0 }
    | none, fp => { footprint := fp, missing := 0 })
    { footprint := none, missing := 0 }

def admittedFootprint (unit : PulledFoot) (default : Option Nat) : Nat :=
  let d := default.getD 0
  if unit.footprint.isNone && unit.missing == 0 then d
  else satAdd (unit.footprint.getD 0) (satMul d unit.missing)

theorem pulled_footprint_is_the_sum :
    admittedFootprint (pullFootprints [some 111, some 222]) (some 10) = 333
      ∧ admittedFootprint (pullFootprints [some 111, none]) (some 10) = 121
      ∧ admittedFootprint (pullFootprints [none, none]) (some 10) = 20
      ∧ admittedFootprint { footprint := none, missing := 0 } (some 10) = 10
      ∧ admittedFootprint { footprint := none, missing := 0 } none = 0
      ∧ admittedFootprint (pullFootprints [some u64Max, some 1]) (some 10) = u64Max
      ∧ admittedFootprint (pullFootprints [some 1, some 2]) (some 10) = 3
      ∧ admittedFootprint (pullFootprints [some 2, some 3]) (some 10) = 5 := by
  decide +revert

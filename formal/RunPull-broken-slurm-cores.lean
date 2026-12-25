def allocationCores (given _slurm : Option Nat) (seen : Nat) : Nat :=
  match given with
  | some n => n
  | none => max seen 1

theorem slurm_cores_fill_absent_cores :
    allocationCores none (some 12) 4 = 12 ∧ allocationCores none (some 0) 4 = 4 := by
  decide +revert

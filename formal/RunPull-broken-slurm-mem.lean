def allocationMem (given _slurm : Option Nat) : Option Nat :=
  given

theorem slurm_memory_fills_absent_memory :
    allocationMem none (some 2048) = some 2048 ∧ allocationMem none (some 0) = none := by
  decide +revert

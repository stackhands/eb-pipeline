def coreLimit : Nat := 4294967295

def allocationCores (given slurm : Option Nat) (seen : Nat) : Nat :=
  match given with
  | some n => n
  | none =>
    match slurm with
    | some n => if 0 < n then n else max seen 1
    | none => max seen 1

theorem absent_cores_fit_u32 :
    allocationCores none none coreLimit = coreLimit
      ∧ allocationCores none none (coreLimit + 1) = coreLimit
      ∧ allocationCores none (some 0) (coreLimit + 1) = coreLimit := by
  decide +revert

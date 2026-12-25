def allocationCores (given slurm : Option Nat) (seen : Nat) : Nat :=
  match given with
  | some n => n
  | none =>
    match slurm with
    | some n => if 0 < n then n else seen
    | none => seen

theorem absent_cores_are_at_least_one :
    allocationCores none none 0 = 1 ∧ allocationCores none (some 0) 0 = 1 := by
  decide +revert

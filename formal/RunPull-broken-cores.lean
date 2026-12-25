def allocationCores (given slurm : Option Nat) (seen : Nat) : Nat :=
  match slurm with
  | some n => if 0 < n then n else max seen 1
  | none =>
    match given with
    | some n => n
    | none => max seen 1

theorem given_cores_are_kept :
    allocationCores (some 6) (some 12) 4 = 6 := by
  decide +revert

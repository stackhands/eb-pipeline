def allocationMem (given slurm : Option Nat) : Option Nat :=
  match given with
  | some m =>
    if 0 < m then some m
    else
      match slurm with
      | some s => if 0 < s then some s else some m
      | none => some m
  | none =>
    match slurm with
    | some m => if 0 < m then some m else none
    | none => none

theorem given_zero_memory_is_kept :
    allocationMem (some 0) (some 2048) = some 0 := by
  decide +revert

def allocationMem (given slurm : Option Nat) : Option Nat :=
  match slurm with
  | some m => if 0 < m then some m else given
  | none => given

theorem given_memory_is_kept :
    allocationMem (some 900) (some 2048) = some 900 := by
  decide +revert

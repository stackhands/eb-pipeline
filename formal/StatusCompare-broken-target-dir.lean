structure RunTarget where
  hasDir : Bool
  hasEntry : Bool
  deriving DecidableEq, Repr

inductive TargetMiss where
  | none
  | directory
  | entry
  deriving DecidableEq, Repr

def missOf (run : RunTarget) : TargetMiss :=
  if !run.hasEntry then .entry else .none

def compareTarget (newest named : Nat) (left right : RunTarget) : (Nat × Nat) × TargetMiss :=
  let miss := missOf left
  let outcome := if miss = .none then missOf right else miss
  ((newest, named), outcome)

theorem a_compared_run_with_no_directory_is_refused :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .directory) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨false, true⟩ =
        ((20260103, 20260101), .directory) := by
  decide

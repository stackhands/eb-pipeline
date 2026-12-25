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
  if !run.hasDir then .directory else .none

def compareTarget (newest named : Nat) (left right : RunTarget) : (Nat × Nat) × TargetMiss :=
  let miss := missOf left
  let outcome := if miss = .none then missOf right else miss
  ((newest, named), outcome)

theorem a_compared_summary_with_no_entry_is_refused :
    compareTarget 20260103 20260101 ⟨true, false⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .entry) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨true, false⟩ =
        ((20260103, 20260101), .entry) := by
  decide

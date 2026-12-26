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
  if !run.hasDir then .directory
  else if !run.hasEntry then .entry
  else .none

def compareTarget (newest named : Nat) (left right : RunTarget) : (Nat × Nat) × TargetMiss :=
  let chosen := if !left.hasDir && right.hasDir then named else newest
  let miss := missOf left
  let outcome := if miss = .none then missOf right else miss
  ((chosen, named), outcome)

theorem target_does_not_replace_the_newest_stamp :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
      ((20260103, 20260101), .directory) := by
  decide

inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.preview
  else if dry then Mode.freshDry
  else Mode.live

def requestedOomRuns : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => true

theorem preview_starts_no_oom :
    requestedOomRuns (mode true true) = false := by
  rfl

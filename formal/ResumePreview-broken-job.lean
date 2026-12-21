inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.preview
  else if dry then Mode.freshDry
  else Mode.live

def quotaRequiresJobId : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => true

theorem preview_requires_no_job_id :
    quotaRequiresJobId (mode true true) = false := by
  rfl

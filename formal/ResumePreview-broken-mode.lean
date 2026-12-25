inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.freshDry
  else if dry then Mode.freshDry
  else Mode.live

def previewWord (skipped : Bool) : String :=
  if skipped then "skip" else "rebuild"

def startsBuild : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

def evaluatesPrior : Mode → Bool
  | Mode.live => true
  | Mode.preview => true
  | Mode.freshDry => false

def logStampDir (stamp : String) (preview : Bool) : String :=
  if preview then stamp ++ "-resume-preview" else stamp

theorem dry_with_resume_is_preview :
    mode true true = Mode.preview := by
  rfl

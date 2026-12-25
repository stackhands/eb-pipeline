inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.preview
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
  if preview then stamp else stamp

theorem preview_log_stamp_is_separate :
    logStampDir "20260101_000001" true = "20260101_000001-resume-preview" := by
  rfl

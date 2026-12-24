inductive SmokeStep where
  | download
  | loadEessi
  | guard
  | prepare
  | stamp
  | failed
  | rotate
  | staged
  | plan
  | cvmfs
  | done
  deriving DecidableEq, Repr

def rank : SmokeStep → Nat
  | .download => 1
  | .loadEessi => 0
  | .guard => 2
  | .prepare => 3
  | .stamp => 4
  | .failed => 5
  | .rotate => 6
  | .staged => 7
  | .plan => 8
  | .cvmfs => 9
  | .done => 10

def mayFollow (earlier later : SmokeStep) : Bool :=
  decide (rank earlier < rank later)

theorem load_follows_download :
    mayFollow .download .loadEessi = true := by
  decide

theorem done_follows_cvmfs :
    mayFollow .cvmfs .done = true := by
  decide

theorem download_does_not_follow_done :
    mayFollow .done .download = false := by
  decide

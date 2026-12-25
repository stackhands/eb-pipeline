inductive ReexecStep where
  | haveApptainer
  | hostDownload
  | exec
  | reuse
  | load
  deriving DecidableEq, Repr

def reexecRank : ReexecStep → Nat
  | .haveApptainer => 0
  | .hostDownload => 2
  | .exec => 1
  | .reuse => 3
  | .load => 4

def reexecFollows (earlier later : ReexecStep) : Bool :=
  decide (reexecRank earlier < reexecRank later)

theorem exec_follows_the_host_download :
    reexecFollows .hostDownload .exec = true := by
  decide

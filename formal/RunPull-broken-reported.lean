inductive LineStatus where
  | finalized
  | elsewhere
  | agentFailed
  deriving DecidableEq, Repr

def unreportedPull (_reported agentOk : Bool) : LineStatus :=
  if agentOk then LineStatus.elsewhere
  else LineStatus.agentFailed

theorem reported_line_is_finalized (agentOk : Bool) :
    unreportedPull true agentOk = LineStatus.finalized := by
  decide +revert

inductive LineStatus where
  | finalized
  | elsewhere
  | agentFailed
  deriving DecidableEq, Repr

def unreportedPull (reported agentOk : Bool) : LineStatus :=
  if reported then LineStatus.finalized
  else if agentOk then LineStatus.finalized
  else LineStatus.agentFailed

theorem unreported_line_of_a_clean_agent_is_elsewhere :
    unreportedPull false true = LineStatus.elsewhere := by
  decide +revert

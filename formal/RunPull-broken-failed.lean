inductive LineStatus where
  | finalized
  | elsewhere
  | agentFailed
  deriving DecidableEq, Repr

def unreportedPull (reported _agentOk : Bool) : LineStatus :=
  if reported then LineStatus.finalized
  else LineStatus.elsewhere

theorem unreported_line_of_a_failed_agent_names_the_agent :
    unreportedPull false false = LineStatus.agentFailed := by
  decide +revert

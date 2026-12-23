inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def pullDecision (pull shardPlan mixedRoles : Bool) : Decision :=
  if !pull then Decision.units
  else if !shardPlan then Decision.agent
  else if mixedRoles then Decision.refused
  else Decision.agent

theorem pull_without_shard_plan_is_refused (mixedRoles : Bool) :
    pullDecision true false mixedRoles = Decision.refused := by
  decide +revert

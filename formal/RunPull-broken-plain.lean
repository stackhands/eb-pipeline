inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def pullDecision (pull shardPlan mixedRoles : Bool) : Decision :=
  if !pull then (if shardPlan then Decision.agent else Decision.units)
  else if !shardPlan then Decision.refused
  else if mixedRoles then Decision.refused
  else Decision.agent

theorem without_pull_units_stay (shardPlan mixedRoles : Bool) :
    pullDecision false shardPlan mixedRoles = Decision.units := by
  decide +revert

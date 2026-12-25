inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def pullDecision (pull shardPlan mixedRoles : Bool) : Decision :=
  if !pull then Decision.units
  else if !shardPlan then Decision.refused
  else if mixedRoles then Decision.refused
  else Decision.units

theorem one_kind_of_node_is_pulled :
    pullDecision true true false = Decision.agent := by
  decide +revert

inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def pullDecision (pull shardPlan _mixedRoles : Bool) : Decision :=
  if !pull then Decision.units
  else if !shardPlan then Decision.refused
  else Decision.agent

theorem cpu_prerequisites_are_refused :
    pullDecision true true true = Decision.refused := by
  decide +revert

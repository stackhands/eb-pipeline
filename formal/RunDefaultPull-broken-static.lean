inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def defaultPull (static sharded workerOk schedule mixedRoles : Bool) : Decision :=
  if !sharded then Decision.units
  else if !workerOk then Decision.units
  else if !schedule then Decision.units
  else if mixedRoles then Decision.units
  else Decision.agent

theorem static_units_stay (sharded workerOk schedule mixedRoles : Bool) :
    defaultPull true sharded workerOk schedule mixedRoles = Decision.units := by
  decide +revert

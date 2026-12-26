/-
  Data invariants for defaultPull in zig/run.zig, and for the options that
  cmdRun in zig/eb_pipeline.zig hands it: what a sharded run does when it
  was given neither --pull nor --static.
-/

inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def defaultPull (static sharded workerOk schedule mixedRoles : Bool) : Decision :=
  if static || !sharded then Decision.units
  else if !workerOk then Decision.units
  else if !schedule then Decision.units
  else if mixedRoles then Decision.units
  else Decision.agent

theorem static_units_stay (sharded workerOk schedule mixedRoles : Bool) :
    defaultPull true sharded workerOk schedule mixedRoles = Decision.units := by
  decide +revert

theorem unsharded_units_stay (static workerOk schedule mixedRoles : Bool) :
    defaultPull static false workerOk schedule mixedRoles = Decision.units := by
  decide +revert

theorem a_schedule_is_pulled_by_default :
    defaultPull false true true true false = Decision.agent := by
  decide +revert

theorem the_default_never_refuses (static sharded workerOk schedule mixedRoles : Bool) :
    defaultPull static sharded workerOk schedule mixedRoles ≠ Decision.refused := by
  decide +revert

theorem the_default_pulls_only_a_plan_it_can
    (static sharded workerOk schedule mixedRoles : Bool) :
    defaultPull static sharded workerOk schedule mixedRoles = Decision.agent ↔
      (static = false ∧ sharded = true ∧ workerOk = true ∧ schedule = true
        ∧ mixedRoles = false) := by
  decide +revert

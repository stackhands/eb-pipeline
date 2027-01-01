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

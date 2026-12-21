inductive Seen where
  | none
  | queued
  | started
  deriving DecidableEq, Repr

inductive Console where
  | silent
  | queued
  | started
  deriving DecidableEq, Repr

def relay (slurm : Bool) (event : Seen) : Console :=
  if !slurm then Console.silent
  else match event with
    | Seen.queued => Console.queued
    | _ => Console.silent

theorem started_worker_is_reported :
    relay true Seen.started = Console.started := by
  decide

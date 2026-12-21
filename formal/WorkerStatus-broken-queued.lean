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
    | Seen.started => Console.started
    | _ => Console.silent

theorem queued_allocation_is_reported :
    relay true Seen.queued = Console.queued := by
  decide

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

def relay (_slurm : Bool) (event : Seen) : Console :=
  match event with
    | Seen.none => Console.silent
    | Seen.queued => Console.queued
    | Seen.started => Console.started

theorem local_run_keeps_its_console (event : Seen) :
    relay false event = Console.silent := by
  cases event <;> decide

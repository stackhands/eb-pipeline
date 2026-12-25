
inductive Run where
  | ok (code : Nat)
  | unreadable
  deriving DecidableEq, Repr

def runProblem : Run → Bool
  | Run.unreadable => false
  | Run.ok code => code != 0

theorem unreadable_run_is_a_problem :
    runProblem Run.unreadable = true ∧ runProblem (Run.ok 0) = false := by
  decide

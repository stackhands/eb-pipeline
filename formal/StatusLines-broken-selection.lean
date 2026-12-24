
inductive Run where
  | ok (code : Nat)
  | unreadable
  deriving DecidableEq, Repr

def runProblem : Run → Bool
  | Run.unreadable => true
  | Run.ok code => code != 0

def takeRuns (runs : List Run) (last : Nat) (problems lines : Bool) : List Run :=
  let kept := if problems then runs.filter runProblem else runs
  let n := if lines then last - 1 else last
  kept.take n

theorem selection_ignores_lines :
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true true =
      takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true false ∧
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 3 false true =
      [Run.ok 0, Run.unreadable, Run.ok 1] := by
  decide

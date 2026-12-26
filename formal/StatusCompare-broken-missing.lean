inductive MissingReport where
  | unnamed
  | named (stamp : Nat)
  deriving DecidableEq, Repr

def loadComparableMissing (_stamp : Nat) : MissingReport :=
  .unnamed

def compareMissing (newest named : Nat) (newestHasSummary namedHasSummary : Bool) : Option MissingReport :=
  if !newestHasSummary then some (.named newest)
  else if !namedHasSummary then some (loadComparableMissing named)
  else none

theorem a_missing_summary_names_the_run_that_lacks_it :
    compareMissing 20260103 20260101 false true = some (.named 20260103) ∧
      compareMissing 20260103 20260101 true false = some (.named 20260101) ∧
      compareMissing 20260103 20260101 true true = none := by
  decide

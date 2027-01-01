import ComparatorChallenges.StatusLinesModel

theorem success_is_not_a_line :
    unfinished Status.success = false := by
  decide

theorem other_statuses_are_lines :
    unfinished Status.failed = true ∧
      unfinished Status.pending = true ∧
        unfinished Status.refused = true ∧
          unfinished Status.skipped = true ∧
            unfinished Status.interrupted = true := by
  decide

theorem lines_keep_package_order :
    linesOf sample true =
      [ (1, Status.failed, 10)
      , (3, Status.pending, 12)
      , (4, Status.refused, 13)
      , (5, Status.skipped, 14)
      , (6, Status.interrupted, 15) ] := by
  decide

theorem plain_text_has_no_package_lines :
    linesOf sample false = [] := by
  decide

theorem unreadable_summary_has_no_package_lines :
    textLines View.missing true = [] ∧ textLines View.missing false = [] := by
  decide

theorem json_stays_one_document :
    jsonDocs true = 1 ∧ jsonDocs false = 1 := by
  decide

theorem json_lines_are_the_unfinished_packages :
    (jsonLines sample true).map lineOf = linesOf sample true := by
  decide

theorem json_without_lines_keeps_every_package :
    jsonLines sample false = sample := by
  decide

theorem unreadable_run_is_a_problem :
    runProblem Run.unreadable = true ∧ runProblem (Run.ok 0) = false := by
  decide

theorem selection_ignores_lines :
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true true =
      takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true false ∧
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 3 false true =
      [Run.ok 0, Run.unreadable, Run.ok 1] := by
  decide

theorem target_lines_stay_on_that_target :
    linesFor twoTargets (some 2) true = [(8, Status.failed, 80)] ∧
      linesFor twoTargets (some 1) true = linesOf sample true ∧
        linesFor twoTargets none false = [] := by
  decide

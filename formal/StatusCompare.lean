import ComparatorChallenges.StatusCompareModel

theorem a_run_compared_with_itself_reports_no_differing_package :
    differing sample sample = [] := by
  decide

theorem a_changed_status_is_a_differing_package :
    differing sample changed = [1] := by
  decide

theorem a_package_only_one_run_has_differs :
    differing sample [⟨2, PkgStatus.success⟩] = [1, 3] := by
  decide

theorem a_list_compared_with_itself_reports_no_differing_package (pkgs : List Pkg) :
    differing pkgs pkgs = [] := by
  unfold differing
  rw [List.filter_eq_nil_iff]
  intro ident _
  simp

theorem newest_run_is_the_greatest_stamp :
    newestStamp [20260101, 20260103, 20260102] = some 20260103 := by
  decide

theorem empty_log_root_has_no_newest :
    newestStamp [] = none := by
  decide

theorem flags_keep_the_newest_and_the_named_run :
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨10, true, true⟩ =
      some (20260103, 20260101) ∧
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨1, false, false⟩ =
      comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨2, true, true⟩ := by
  decide

theorem target_does_not_replace_the_newest_stamp :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
      ((20260103, 20260101), .directory) := by
  decide

theorem a_compared_run_with_no_directory_is_refused :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .directory) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨false, true⟩ =
        ((20260103, 20260101), .directory) := by
  decide

theorem a_compared_summary_with_no_entry_is_refused :
    compareTarget 20260103 20260101 ⟨true, false⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .entry) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨true, false⟩ =
        ((20260103, 20260101), .entry) := by
  decide

theorem a_missing_summary_names_the_run_that_lacks_it :
    compareMissing 20260103 20260101 false true = some (.named 20260103) ∧
      compareMissing 20260103 20260101 true false = some (.named 20260101) ∧
      compareMissing 20260103 20260101 true true = none := by
  decide

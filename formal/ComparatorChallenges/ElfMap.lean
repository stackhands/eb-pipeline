import ComparatorChallenges.ElfMapModel

theorem inspected_files_leave_no_mapping :
    mappingsLeft 0 [1, 2, 3] = 0 := by
  sorry

theorem second_interpreter_is_refused :
    headersAccepted [.interp, .other, .interp] = false := by
  sorry

theorem second_dynamic_is_refused :
    headersAccepted [.dynamic, .dynamic] = false := by
  sorry

theorem one_of_each_header_is_accepted :
    headersAccepted [.interp, .dynamic, .other] = true := by
  sorry

/-
  Data invariants for walk and parse in zig/elf_check.zig.
-/
import ComparatorChallenges.ElfMapModel

theorem inspected_files_leave_no_mapping :
    mappingsLeft 0 [1, 2, 3] = 0 := by
  decide

theorem second_interpreter_is_refused :
    headersAccepted [.interp, .other, .interp] = false := by
  decide

theorem second_dynamic_is_refused :
    headersAccepted [.dynamic, .dynamic] = false := by
  decide

theorem one_of_each_header_is_accepted :
    headersAccepted [.interp, .dynamic, .other] = true := by
  decide

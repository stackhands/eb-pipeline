import ComparatorChallenges.ElfCheckModel

theorem plain_file_is_ignored (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .plain interp libs = true := by
  sorry

theorem malformed_elf_is_refused (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .malformed interp libs = false := by
  sorry

theorem foreign_interpreter_is_refused (libs : List ElfPlace) :
    elfInspect .elf (some .foreign) libs = false := by
  sorry

theorem eessi_interpreter_is_accepted :
    elfInspect .elf (some .eessi) [.eessi, .install] = true := by
  sorry

theorem foreign_library_is_refused (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .elf interp (.foreign :: libs) = false := by
  sorry

theorem origin_library_is_accepted :
    elfInspect .elf none [.origin] = true := by
  sorry

theorem sibling_prefix_is_refused :
    elfInterpreterOk .sibling = false ∧ elfLibraryOk .sibling = false := by
  sorry

theorem hyphen_becomes_min :
    ebRootName [.kept, .dash, .kept] = [.kept, .min, .kept] := by
  sorry

theorem plus_becomes_plus :
    ebRootName [.kept, .plus, .plus] = [.kept, .plus, .plus] := by
  sorry

theorem dot_is_dropped :
    ebRootName [.kept, .dot, .kept] = [.kept, .kept] := by
  sorry

theorem software_flag_is_kept :
    lineSoftwareRoot [.software, .install] = some .software := by
  sorry

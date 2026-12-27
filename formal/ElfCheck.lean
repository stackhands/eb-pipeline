/-
  Data invariants for underRoot, originRelative, interpreterAllowed,
  libraryAllowed, inspect and ebRootName in zig/elf_check.zig, and for
  lineSoftwareRoot in zig/plan.zig.
-/
import ComparatorChallenges.ElfCheckModel

theorem plain_file_is_ignored (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .plain interp libs = true := by
  rfl

theorem malformed_elf_is_refused (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .malformed interp libs = false := by
  rfl

theorem foreign_interpreter_is_refused (libs : List ElfPlace) :
    elfInspect .elf (some .foreign) libs = false := by
  rfl

theorem eessi_interpreter_is_accepted :
    elfInspect .elf (some .eessi) [.eessi, .install] = true := by
  rfl

theorem foreign_library_is_refused (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .elf interp (.foreign :: libs) = false := by
  cases interp with
  | none => rfl
  | some p => cases p <;> rfl

theorem origin_library_is_accepted :
    elfInspect .elf none [.origin] = true := by
  rfl

theorem sibling_prefix_is_refused :
    elfInterpreterOk .sibling = false ∧ elfLibraryOk .sibling = false := by
  decide

theorem hyphen_becomes_min :
    ebRootName [.kept, .dash, .kept] = [.kept, .min, .kept] := by
  decide

theorem plus_becomes_plus :
    ebRootName [.kept, .plus, .plus] = [.kept, .plus, .plus] := by
  decide

theorem dot_is_dropped :
    ebRootName [.kept, .dot, .kept] = [.kept, .kept] := by
  decide

theorem software_flag_is_kept :
    lineSoftwareRoot [.software, .install] = some .software := by
  decide

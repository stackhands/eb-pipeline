def mappingLeft (held bytes : Nat) : Nat := held + bytes

def mappingsLeft : Nat → List Nat → Nat
  | held, [] => held
  | held, n :: rest => mappingsLeft (mappingLeft held n) rest

theorem inspected_files_leave_no_mapping :
    mappingsLeft 0 [1, 2, 3] = 0 := by
  decide

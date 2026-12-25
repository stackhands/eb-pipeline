import ComparatorChallenges.Model

/-
  Trusted statements for Words.
  The solution module FuzzInputs proves these statements.
-/

theorem split_args_keeps_plain_token (x y z : ArgByte) :
    plainToken [x, y, z] = true → splitArgsModel [x, y, z] = [[x, y, z]] := by
  sorry

theorem shell_parse_names_shells (s : ShellName) :
    shellParse s = (if s == .other then none else some s) := by
  sorry

theorem lmod_reads_status_document (d : LmodDoc) :
    lmodParse d = (d == .status) := by
  sorry

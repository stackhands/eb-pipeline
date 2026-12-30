import ComparatorChallenges.Model

theorem split_args_keeps_plain_token (x y z : ArgByte) :
    plainToken [x, y, z] = true → splitArgsModel [x, y, z] = [[x, y, z]] := by
  cases z <;> cases y <;> cases x <;> decide

theorem shell_parse_names_shells (s : ShellName) :
    shellParse s = (if s == .other then none else some s) := by
  cases s <;> decide

theorem lmod_reads_status_document (d : LmodDoc) :
    lmodParse d = (d == .status) := by
  cases d <;> decide

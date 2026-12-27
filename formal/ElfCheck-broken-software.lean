inductive RootFlag where
  | software
  | install
  deriving DecidableEq, Repr

def lineSoftwareRoot (flags : List RootFlag) : Option RootFlag :=
  flags.getLast?

theorem software_flag_is_kept :
    lineSoftwareRoot [.software, .install] = some .software := by
  decide

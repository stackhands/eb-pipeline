def installAllowed (checked : Bool) (matched : Bool) : Bool :=
  checked || matched

theorem install_needs_a_matching_checksum :
    installAllowed true true = true := by
  decide

theorem unchecked_release_is_not_installed :
    installAllowed false true = false := by
  decide

theorem mismatched_release_is_not_installed :
    installAllowed true false = false := by
  decide

import ComparatorChallenges.ModuleExecModel

theorem setup_file_wins :
    choose true true true true = .setup := by
  decide

theorem site_lmod_before_discovery :
    choose false true true true = .siteLmod := by
  decide

theorem discovery_before_known_setup :
    choose false false true true = .lmod := by
  decide

theorem known_setup_when_discovery_fails :
    choose false false false true = .knownSetup := by
  decide

theorem nothing_found_is_refused :
    choose false false false false = .refused := by
  decide

theorem named_setup_with_a_command :
    locate true true true true true true = .setup := by
  decide

theorem named_setup_without_a_command_refuses :
    locate true false true true true true = .refused := by
  decide

theorem site_lmod_before_later_sources :
    locate false false true true true true = .siteLmod := by
  decide

theorem discovered_lmod_before_environment_modules :
    locate false false false true true true = .lmod := by
  decide

theorem environment_modules_before_known_setup :
    locate false false false false true true = .modules := by
  decide

theorem known_setup_when_nothing_earlier_is_found :
    locate false false false false false true = .knownSetup := by
  decide

theorem no_module_command_is_refused :
    locate false false false false false false = .refused := by
  decide

theorem comment_only_setup_ignores_ambient_commands :
    setupCommand false false false false true false true true true = .none := by
  decide

theorem sourced_command_before_ambient_commands :
    setupCommand false false true false true false true true true = .sourced := by
  decide

theorem sourced_command_before_assigned_commands :
    setupCommand false false true true true true true true true = .sourced := by
  decide

theorem assigned_lmod_is_the_setup_command :
    setupCommand false false false true true false false true true = .lmod := by
  decide

theorem assigned_modules_is_the_setup_command :
    setupCommand false false false false false true true true true = .modules := by
  decide

theorem beside_lmod_is_the_setup_command :
    setupCommand true true true true true true true true true = .lmod := by
  decide

theorem modulecmd_in_file_is_the_setup_command :
    setupCommand false true true true true true true true true = .modules := by
  decide

theorem no_phase_starts_a_shell :
    startsShell .locate = false := by
  decide

theorem shell_flag_starts_no_phase :
    startsShell .locate = false ∧
    startsShell .purge = false ∧
    startsShell .use = false ∧
    startsShell .load = false ∧
    startsShell .exec = false ∧
    startsShell .stop = false := by
  decide

import ComparatorChallenges.ModuleExecModel

theorem use_follows_purge :
    phaseNext .purge = .use := by
  decide

theorem load_follows_use :
    phaseNext .use = .load := by
  decide

theorem exec_follows_load :
    phaseNext .load = .exec := by
  decide

theorem found_module_command_purges :
    afterLocate true = .purge := by
  decide

theorem missing_module_command_stops :
    afterLocate false = .stop := by
  decide

theorem exec_after_modules :
    mayExec true true true = true := by
  decide

theorem no_exec_after_failed_load :
    mayExec true false true = false := by
  decide

theorem no_exec_without_a_module_command :
    mayExec true true false = false := by
  decide

theorem lmod_is_applied_through_lmod_python :
    runner .lmod = .lmodPython := by
  decide

theorem environment_modules_is_applied_through_modulecmd_python :
    runner .modules = .modulecmdPython := by
  decide

theorem lmod_uses_lmod_python :
    applier .lmod = .lmodPython := by
  decide

theorem modules_use_modulecmd_python :
    applier .modules = .modulecmdPython := by
  decide

theorem neither_kind_starts_a_shell :
    applier .lmod ≠ .shell ∧ applier .modules ≠ .shell := by
  decide

theorem requested_shell_is_ignored :
    shellRequested true = false := by
  decide

theorem eessi_lmod_and_modulepath_share_a_repository :
    ∀ cvmfsRepoSet : Bool, eessiLmodRepo cvmfsRepoSet = eessiModulePathRepo cvmfsRepoSet := by
  decide

theorem eessi_lmod_from_EESSI_CVMFS_REPO :
    eessiLmodRepo true = .cvmfsRepo := by
  decide

theorem eessi_lmod_from_the_public_repository :
    eessiLmodRepo false = .publicRepo := by
  decide

theorem commented_modulecmd_names_no_command :
    modulecmdOf [(true, true)] 0 = none := by
  decide

theorem later_modulecmd_after_a_missing_one :
    modulecmdOf [(false, false), (false, true)] 0 = some 1 := by
  decide

theorem sourced_leftover_keeps_assigned_lmod :
    setupCommand false false false true (assignedCommandReady true true) false false true true = .lmod := by
  decide

theorem sourced_leftover_keeps_assigned_modules :
    setupCommand false false false false false true (assignedCommandReady true true) true true = .modules := by
  decide

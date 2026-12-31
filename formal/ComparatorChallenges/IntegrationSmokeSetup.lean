import ComparatorChallenges.IntegrationSmokeModel

theorem load_follows_download :
    mayFollow .download .loadEessi = true := by
  decide

theorem done_follows_cvmfs :
    mayFollow .cvmfs .done = true := by
  decide

theorem download_does_not_follow_done :
    mayFollow .done .download = false := by
  decide

theorem steps_increase :
    mayFollow .download .loadEessi = true ∧
    mayFollow .loadEessi .guard = true ∧
    mayFollow .guard .prepare = true ∧
    mayFollow .prepare .stamp = true ∧
    mayFollow .stamp .failed = true ∧
    mayFollow .failed .rotate = true ∧
    mayFollow .rotate .staged = true ∧
    mayFollow .staged .plan = true ∧
    mayFollow .plan .cvmfs = true ∧
    mayFollow .cvmfs .done = true := by
  decide

theorem install_needs_a_matching_checksum :
    installAllowed true true = true := by
  decide

theorem unchecked_release_is_not_installed :
    installAllowed false true = false := by
  decide

theorem mismatched_release_is_not_installed :
    installAllowed true false = false := by
  decide

theorem download_follows_the_apptainer_check :
    reexecFollows .haveApptainer .hostDownload = true := by
  decide

theorem exec_follows_the_host_download :
    reexecFollows .hostDownload .exec = true := by
  decide

theorem reuse_follows_exec :
    reexecFollows .exec .reuse = true := by
  decide

theorem load_follows_reuse :
    reexecFollows .reuse .load = true := by
  decide

theorem exec_does_not_follow_load :
    reexecFollows .load .exec = false := by
  decide

theorem ready_tools_are_reused :
    reuseAllowed true true true = true := by
  decide

theorem reuse_outside_the_image_is_refused :
    reuseAllowed false true true = false := by
  decide

theorem reuse_without_the_ready_flag_is_refused :
    reuseAllowed true false true = false := by
  decide

theorem reuse_without_the_tools_is_refused :
    reuseAllowed true true false = false := by
  decide

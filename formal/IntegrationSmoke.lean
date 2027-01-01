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

theorem plain_name_matches :
    checksumFor "abc  SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem starred_name_matches :
    checksumFor "abc *SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem other_name_misses :
    checksumFor "abc  other\n" "SmokeStamp" = none := by
  decide

theorem shard_zero_is_accepted :
    shardAccepted 0 = true := by
  decide

theorem shard_three_is_accepted :
    shardAccepted 3 = true := by
  decide

theorem shard_one_is_refused :
    shardAccepted 1 = false := by
  decide

theorem shard_two_is_refused :
    shardAccepted 2 = false := by
  decide

theorem stub_list_is_recorded :
    stubRecorded "list" = true := by
  decide

theorem stub_unknown_is_refused :
    stubRecorded "nope" = false := by
  decide

theorem stub_trace_publishes :
    stubTrace = "list\ntransaction repo.example\nsync --marker\npublish repo.example\n" := by
  decide

theorem machine_returns_accepted_architecture :
    machineName true "x86_64" "reused" = some "x86_64" ∧
    machineName true "aarch64" "reused" = some "aarch64" ∧
    machineName true "arm64" "reused" = some "aarch64" := by
  decide

theorem failed_uname_is_refused :
    machineName false "x86_64" "reused" = none := by
  decide

theorem relative_work_is_resolved :
    workDir "/srv/smoke" "work" = "/srv/smoke/work" ∧
    workDir "/srv/smoke" "tmp/integration-smoke.abc" = "/srv/smoke/tmp/integration-smoke.abc" ∧
    absolutePath (workDir "/srv/smoke" "work") = true := by
  decide

theorem absolute_work_stays :
    workDir "/srv/smoke" "/data/work" = "/data/work" := by
  decide

import ComparatorChallenges.IntegrationSmokeModel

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

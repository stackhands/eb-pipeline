import ComparatorChallenges.ResumePreviewModel

theorem dry_with_resume_is_preview :
    mode true true = Mode.preview := by
  rfl

theorem dry_without_resume_is_fresh :
    mode true false = Mode.freshDry := by
  rfl

theorem preview_evaluates_prior :
    evaluatesPrior (mode true true) = true := by
  rfl

theorem preview_starts_no_build :
    startsBuild (mode true true) = false := by
  rfl

theorem skipped_unit_is_skip :
    previewWord true = "skip" := by
  rfl

theorem rebuilt_unit_is_rebuild :
    previewWord false = "rebuild" := by
  rfl

theorem preview_log_stamp_is_separate :
    logStampDir "20260101_000001" true = "20260101_000001-resume-preview" := by
  rfl

theorem live_log_stamp_stays :
    logStampDir "20260101_000001" false = "20260101_000001" := by
  rfl

theorem scope_log_dir_preview :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" true
      = "/opt/logs/20260101_000000-resume-preview/cpu" := by
  rfl

theorem scope_log_dir_live :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" false
      = "/opt/logs/20260101_000000/cpu" := by
  let _ := String.ofList []
  let _ := Char.ofNat 0
  rfl

theorem shard_dir_preview :
    plannerShardDir "/scratch/shards" "r1" true = "/scratch/shards/.resume-preview/r1-resume-preview" := by
  rfl

theorem shard_dir_live :
    plannerShardDir "/scratch/shards" "r1" false = "/scratch/shards/r1" := by
  rfl

theorem preview_shard_dir_avoids_suffixed_run_id :
    plannerShardDir "/scratch/shards" "r1" true ≠ plannerShardDir "/scratch/shards" "r1-resume-preview" false := by
  decide

theorem preview_starts_no_oom :
    requestedOomRuns (mode true true) = false := by
  rfl

theorem preview_requires_no_job_id :
    quotaRequiresJobId (mode true true) = false := by
  rfl

theorem exit_codes :
    codeNat .ok = 0 ∧ codeNat .usage = 2 ∧ codeNat .refused = 78 := by
  decide

theorem preview_never_fetches :
    previewEvery (fun r => !(outcome r).fetchesSources) = true := by
  decide

theorem preview_never_builds :
    previewEvery (fun r => !(outcome r).startsBuild) = true := by
  decide

theorem preview_writes_no_run_summary :
    previewEvery (fun r => !(outcome r).writesRunSummary) = true := by
  decide

theorem preview_writes_no_result_metrics_or_summary :
    previewEvery (fun r =>
      !(outcome r).writesResult &&
      !(outcome r).writesMetrics &&
      !(outcome r).writesSummary) = true := by
  decide

theorem preview_disabled_exits_2 :
    previewEvery (fun r =>
      r.enabled ||
        ((outcome r).code == .usage &&
          codeNat (outcome r).code == 2 &&
          !(outcome r).readsPrior &&
          !(outcome r).runsIdentity &&
          !(outcome r).printsWords &&
          !(outcome r).separateDirs &&
          (outcome r).checksVersions)) = true := by
  decide

theorem preview_mismatch_exits_78 :
    previewEvery (fun r =>
      !r.enabled || r.identityMatch ||
        ((outcome r).code == .refused &&
          codeNat (outcome r).code == 78 &&
          (outcome r).readsPrior &&
          (outcome r).runsIdentity &&
          !(outcome r).runsShard &&
          !(outcome r).printsWords &&
          !(outcome r).fetchesSources &&
          !(outcome r).startsBuild &&
          !(outcome r).writesResult &&
          !(outcome r).writesMetrics &&
          !(outcome r).writesSummary &&
          (outcome r).separateDirs &&
          !(outcome r).attests &&
          !(outcome r).holdsRotate)) = true := by
  decide

theorem preview_match_prints_skip :
    previewEvery (fun r =>
      !r.enabled || !r.identityMatch || !r.skipped ||
        ((outcome r).code == .ok &&
          codeNat (outcome r).code == 0 &&
          (outcome r).printsWords &&
          (outcome r).word == "skip" &&
          (outcome r).runsIdentity &&
          (outcome r).runsShard == r.shardConfigured &&
          (outcome r).separateDirs)) = true := by
  let _ := String.ofList []
  let _ := Char.ofNat 0
  decide

theorem preview_match_prints_rebuild :
    previewEvery (fun r =>
      !r.enabled || !r.identityMatch || r.skipped ||
        ((outcome r).printsWords && (outcome r).word == "rebuild")) = true := by
  decide

theorem preview_checks_versions :
    previewEvery (fun r => (outcome r).checksVersions) = true := by
  decide

theorem preview_skips_attest_and_rotate :
    previewEvery (fun r => !(outcome r).attests && !(outcome r).holdsRotate) = true := by
  decide

theorem fresh_dry_starts_nothing :
    freshEvery (fun r =>
      (outcome r).code == .ok &&
      !(outcome r).readsPrior &&
      !(outcome r).runsIdentity &&
      !(outcome r).runsShard &&
      !(outcome r).fetchesSources &&
      !(outcome r).startsBuild &&
      !(outcome r).writesResult &&
      !(outcome r).writesMetrics &&
      !(outcome r).writesSummary &&
      !(outcome r).printsWords &&
      !(outcome r).separateDirs &&
      !(outcome r).checksVersions &&
      !(outcome r).attests &&
      !(outcome r).holdsRotate) = true := by
  decide

theorem live_mismatch_exits_78 :
    liveEvery (fun r =>
      !r.enabled || r.identityMatch ||
        ((outcome r).code == .refused &&
          codeNat (outcome r).code == 78 &&
          (outcome r).readsPrior &&
          (outcome r).runsIdentity &&
          !(outcome r).runsShard &&
          !(outcome r).fetchesSources &&
          !(outcome r).startsBuild &&
          !(outcome r).printsWords &&
          (outcome r).writesResult == r.askResult &&
          (outcome r).writesMetrics == r.askMetrics &&
          (outcome r).writesSummary == r.askSummary &&
          !(outcome r).separateDirs &&
          (outcome r).attests == r.attestOn &&
          (outcome r).holdsRotate == r.rotateOn)) = true := by
  decide

theorem live_match_fetches_and_builds :
    liveEvery (fun r =>
      !r.enabled || !r.identityMatch ||
        ((outcome r).fetchesSources &&
          (outcome r).startsBuild &&
          !(outcome r).printsWords &&
          (outcome r).writesResult == r.askResult &&
          (outcome r).writesMetrics == r.askMetrics &&
          (outcome r).writesSummary == r.askSummary)) = true := by
  decide

theorem live_records_run_summary :
    liveEvery (fun r => !r.enabled || (outcome r).writesRunSummary) = true := by
  decide

theorem plain_live_records_run_summary :
    plainEvery (fun r => (outcome r).writesRunSummary) = true := by
  decide

theorem two_units_partition :
    countWord [true, false] true = 1 ∧
      countWord [true, false] false = 1 ∧
        countWord [true, false] true + countWord [true, false] false = 2 := by
  decide

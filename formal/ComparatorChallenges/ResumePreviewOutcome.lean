import ComparatorChallenges.ResumePreviewModel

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

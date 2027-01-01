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

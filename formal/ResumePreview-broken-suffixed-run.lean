def plannerShardDir (base runId : String) (preview : Bool) : String :=
  if preview then base ++ "/" ++ runId ++ "-resume-preview" else base ++ "/" ++ runId

theorem preview_shard_dir_avoids_suffixed_run_id :
    plannerShardDir "/scratch/shards" "r1" true ≠ plannerShardDir "/scratch/shards" "r1-resume-preview" false := by
  decide

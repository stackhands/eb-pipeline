def plannerShardDir (base runId : String) (preview : Bool) : String :=
  if preview then base ++ "/" ++ runId ++ "" else base ++ "/" ++ runId

theorem shard_dir_preview :
    plannerShardDir "/scratch/shards" "r1" true = "/scratch/shards/.resume-preview/r1-resume-preview" := by
  rfl

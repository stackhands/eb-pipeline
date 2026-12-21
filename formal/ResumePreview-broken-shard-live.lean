def plannerShardDir (base runId : String) (preview : Bool) : String :=
  if preview then base ++ "/.resume-preview/" ++ runId ++ "-resume-preview" else base ++ "/.resume-preview/" ++ runId ++ "-resume-preview"

theorem shard_dir_live :
    plannerShardDir "/scratch/shards" "r1" false = "/scratch/shards/r1" := by
  rfl

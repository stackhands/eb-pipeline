def scopeLogDir (root stamp target : String) (preview : Bool) : String :=
  if preview then root ++ "/" ++ stamp ++ "/" ++ target
  else root ++ "/" ++ stamp ++ "/" ++ target

theorem scope_log_dir_preview :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" true
      = "/opt/logs/20260101_000000-resume-preview/cpu" := by
  rfl

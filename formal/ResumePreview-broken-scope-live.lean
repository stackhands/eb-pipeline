def scopeLogDir (root stamp target : String) (preview : Bool) : String :=
  if preview then root ++ "/" ++ stamp ++ "-resume-preview/" ++ target
  else root ++ "/" ++ stamp ++ "-resume-preview/" ++ target

theorem scope_log_dir_live :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" false
      = "/opt/logs/20260101_000000/cpu" := by
  rfl

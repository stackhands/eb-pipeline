def absolutePath (p : String) : Bool :=
  match p.toList with
  | '/' :: _ => true
  | _ => false

def workDir (_cwd dir : String) : String :=
  dir

theorem relative_work_is_resolved :
    workDir "/srv/smoke" "work" = "/srv/smoke/work" ∧
    workDir "/srv/smoke" "tmp/integration-smoke.abc" = "/srv/smoke/tmp/integration-smoke.abc" ∧
    absolutePath (workDir "/srv/smoke" "work") = true := by
  decide

theorem absolute_work_stays :
    workDir "/srv/smoke" "/data/work" = "/data/work" := by
  decide

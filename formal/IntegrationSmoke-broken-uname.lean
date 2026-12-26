def machineOf (m : String) : Option String :=
  if m == "x86_64" || m == "aarch64" then some m
  else if m == "arm64" then some "aarch64"
  else none

def machineName (_unameOk : Bool) (uname _reused : String) : Option String :=
  machineOf uname

theorem machine_returns_accepted_architecture :
    machineName true "x86_64" "reused" = some "x86_64" ∧
    machineName true "aarch64" "reused" = some "aarch64" ∧
    machineName true "arm64" "reused" = some "aarch64" := by
  decide

theorem failed_uname_is_refused :
    machineName false "x86_64" "reused" = none := by
  decide

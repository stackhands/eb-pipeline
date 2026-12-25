/-
  Data invariants for run, machine, makeWork and workDir in examples/integration-smoke.zig.
-/

inductive SmokeStep where
  | download
  | loadEessi
  | guard
  | prepare
  | stamp
  | failed
  | rotate
  | staged
  | plan
  | cvmfs
  | done
  deriving DecidableEq, Repr

def rank : SmokeStep → Nat
  | .download => 0
  | .loadEessi => 1
  | .guard => 2
  | .prepare => 3
  | .stamp => 4
  | .failed => 5
  | .rotate => 6
  | .staged => 7
  | .plan => 8
  | .cvmfs => 9
  | .done => 10

def mayFollow (earlier later : SmokeStep) : Bool :=
  decide (rank earlier < rank later)

theorem load_follows_download :
    mayFollow .download .loadEessi = true := by
  decide

theorem done_follows_cvmfs :
    mayFollow .cvmfs .done = true := by
  decide

theorem download_does_not_follow_done :
    mayFollow .done .download = false := by
  decide

theorem steps_increase :
    mayFollow .download .loadEessi = true ∧
    mayFollow .loadEessi .guard = true ∧
    mayFollow .guard .prepare = true ∧
    mayFollow .prepare .stamp = true ∧
    mayFollow .stamp .failed = true ∧
    mayFollow .failed .rotate = true ∧
    mayFollow .rotate .staged = true ∧
    mayFollow .staged .plan = true ∧
    mayFollow .plan .cvmfs = true ∧
    mayFollow .cvmfs .done = true := by
  decide

def installAllowed (checked : Bool) (matched : Bool) : Bool :=
  checked && matched

theorem install_needs_a_matching_checksum :
    installAllowed true true = true := by
  decide

theorem unchecked_release_is_not_installed :
    installAllowed false true = false := by
  decide

theorem mismatched_release_is_not_installed :
    installAllowed true false = false := by
  decide

inductive ReexecStep where
  | haveApptainer
  | hostDownload
  | exec
  | reuse
  | load
  deriving DecidableEq, Repr

def reexecRank : ReexecStep → Nat
  | .haveApptainer => 0
  | .hostDownload => 1
  | .exec => 2
  | .reuse => 3
  | .load => 4

def reexecFollows (earlier later : ReexecStep) : Bool :=
  decide (reexecRank earlier < reexecRank later)

theorem download_follows_the_apptainer_check :
    reexecFollows .haveApptainer .hostDownload = true := by
  decide

theorem exec_follows_the_host_download :
    reexecFollows .hostDownload .exec = true := by
  decide

theorem reuse_follows_exec :
    reexecFollows .exec .reuse = true := by
  decide

theorem load_follows_reuse :
    reexecFollows .reuse .load = true := by
  decide

theorem exec_does_not_follow_load :
    reexecFollows .load .exec = false := by
  decide

def reuseAllowed (inside ready tools : Bool) : Bool :=
  inside && ready && tools

theorem ready_tools_are_reused :
    reuseAllowed true true true = true := by
  decide

theorem reuse_outside_the_image_is_refused :
    reuseAllowed false true true = false := by
  decide

theorem reuse_without_the_ready_flag_is_refused :
    reuseAllowed true false true = false := by
  decide

theorem reuse_without_the_tools_is_refused :
    reuseAllowed true true false = false := by
  decide

def skipWs : List Char → List Char
  | [] => []
  | c :: cs => if c = ' ' || c = '\t' then skipWs cs else c :: cs

def takeWord : List Char → List Char × List Char
  | [] => ([], [])
  | c :: cs =>
    if c = ' ' || c = '\t' then ([], c :: cs)
    else
      let (w, rest) := takeWord cs
      (c :: w, rest)

def twoFields (line : List Char) : Option (String × String) :=
  let s1 := skipWs line
  let (w1, r1) := takeWord s1
  if w1.isEmpty then none else
    let s2 := skipWs r1
    let (w2, _) := takeWord s2
    if w2.isEmpty then none else some (String.ofList w1, String.ofList w2)

def stripStar (s : String) : String :=
  match s.toList with
  | '*' :: cs => String.ofList cs
  | _ => s

def linesOf (cs : List Char) : List (List Char) :=
  go cs [] []
where
  go : List Char → List Char → List (List Char) → List (List Char)
  | [], cur, acc => (cur.reverse :: acc).reverse
  | '\n' :: rest, cur, acc => go rest [] (cur.reverse :: acc)
  | c :: rest, cur, acc => go rest (c :: cur) acc

def checksumFor (sums name : String) : Option String :=
  go (linesOf sums.toList)
where
  go : List (List Char) → Option String
  | [] => none
  | line :: rest =>
    match twoFields line with
    | some (h, n) => if stripStar n = name then some h else go rest
    | none => go rest

theorem plain_name_matches :
    checksumFor "abc  SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem starred_name_matches :
    checksumFor "abc *SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem other_name_misses :
    checksumFor "abc  other\n" "SmokeStamp" = none := by
  decide

def shardAccepted (status : Nat) : Bool :=
  status == 0 || status == 3

theorem shard_zero_is_accepted :
    shardAccepted 0 = true := by
  decide

theorem shard_three_is_accepted :
    shardAccepted 3 = true := by
  decide

theorem shard_one_is_refused :
    shardAccepted 1 = false := by
  decide

theorem shard_two_is_refused :
    shardAccepted 2 = false := by
  decide

def stubRecorded (op : String) : Bool :=
  op == "list" || op == "transaction" || op == "publish" || op == "abort"

theorem stub_list_is_recorded :
    stubRecorded "list" = true := by
  decide

theorem stub_unknown_is_refused :
    stubRecorded "nope" = false := by
  decide

def stubTrace : String :=
  "list\ntransaction repo.example\nsync --marker\npublish repo.example\n"

theorem stub_trace_publishes :
    stubTrace = "list\ntransaction repo.example\nsync --marker\npublish repo.example\n" := by
  decide

def machineOf (m : String) : Option String :=
  if m == "x86_64" || m == "aarch64" then some m
  else if m == "arm64" then some "aarch64"
  else none

def machineName (unameOk : Bool) (uname _reused : String) : Option String :=
  if unameOk then machineOf uname else none

theorem machine_returns_accepted_architecture :
    machineName true "x86_64" "reused" = some "x86_64" ∧
    machineName true "aarch64" "reused" = some "aarch64" ∧
    machineName true "arm64" "reused" = some "aarch64" := by
  decide

theorem failed_uname_is_refused :
    machineName false "x86_64" "reused" = none := by
  decide

def absolutePath (p : String) : Bool :=
  match p.toList with
  | '/' :: _ => true
  | _ => false

def joinWork (cwd dir : String) : String :=
  if cwd == "/" then "/" ++ dir else cwd ++ "/" ++ dir

def workDir (cwd dir : String) : String :=
  if absolutePath dir then dir else joinWork cwd dir

theorem relative_work_is_resolved :
    workDir "/srv/smoke" "work" = "/srv/smoke/work" ∧
    workDir "/srv/smoke" "tmp/integration-smoke.abc" = "/srv/smoke/tmp/integration-smoke.abc" ∧
    absolutePath (workDir "/srv/smoke" "work") = true := by
  decide

theorem absolute_work_stays :
    workDir "/srv/smoke" "/data/work" = "/data/work" := by
  decide

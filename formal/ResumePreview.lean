/-
  Data invariants for previewWord in zig/resume.zig, Scope.logDir in zig/resolve.zig,
  Planner.shardDir in zig/plan.zig, the resume preview branch of run in zig/run.zig,
  and the resume gate of cmdRunInner in zig/eb_pipeline.zig.
  Scope.logDir and Planner.shardDir trim trailing slashes before the join below.
  writesSummary is the file named by --summary.
  writesRunSummary is summary.json from writeSummary in zig/eb_pipeline.zig.
  writeSummary runs only when the run is not a dry run.
-/

inductive Mode where
  | freshDry
  | preview
  | live
  deriving DecidableEq, Repr

def mode (dry resume : Bool) : Mode :=
  if dry && resume then Mode.preview
  else if dry then Mode.freshDry
  else Mode.live

def previewWord (skipped : Bool) : String :=
  if skipped then "skip" else "rebuild"

def startsBuild : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

def evaluatesPrior : Mode → Bool
  | Mode.live => true
  | Mode.preview => true
  | Mode.freshDry => false

def logStampDir (stamp : String) (preview : Bool) : String :=
  if preview then stamp ++ "-resume-preview" else stamp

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

def scopeLogDir (root stamp target : String) (preview : Bool) : String :=
  if preview then root ++ "/" ++ stamp ++ "-resume-preview/" ++ target
  else root ++ "/" ++ stamp ++ "/" ++ target

def plannerShardDir (base runId : String) (preview : Bool) : String :=
  if preview then base ++ "/.resume-preview/" ++ runId ++ "-resume-preview" else base ++ "/" ++ runId

theorem scope_log_dir_preview :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" true
      = "/opt/logs/20260101_000000-resume-preview/cpu" := by
  rfl

theorem scope_log_dir_live :
    scopeLogDir "/opt/logs" "20260101_000000" "cpu" false
      = "/opt/logs/20260101_000000/cpu" := by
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

def requestedOomRuns : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

def quotaRequiresJobId : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

theorem preview_starts_no_oom :
    requestedOomRuns (mode true true) = false := by
  rfl

theorem preview_requires_no_job_id :
    quotaRequiresJobId (mode true true) = false := by
  rfl

inductive Code where
  | ok
  | usage
  | refused
  deriving DecidableEq, BEq, Repr

def codeNat : Code → Nat
  | .ok => 0
  | .usage => 2
  | .refused => 78

theorem exit_codes :
    codeNat .ok = 0 ∧ codeNat .usage = 2 ∧ codeNat .refused = 78 := by
  decide

structure Request where
  dry : Bool
  resume : Bool
  enabled : Bool
  identityMatch : Bool
  skipped : Bool
  shardConfigured : Bool
  askResult : Bool
  askMetrics : Bool
  askSummary : Bool
  attestOn : Bool
  rotateOn : Bool
  deriving DecidableEq, Repr

structure Outcome where
  code : Code
  readsPrior : Bool
  runsIdentity : Bool
  runsShard : Bool
  fetchesSources : Bool
  startsBuild : Bool
  writesResult : Bool
  writesMetrics : Bool
  writesSummary : Bool
  writesRunSummary : Bool
  printsWords : Bool
  word : String
  separateDirs : Bool
  checksVersions : Bool
  attests : Bool
  holdsRotate : Bool
  deriving DecidableEq, BEq, Repr

def outcome (r : Request) : Outcome :=
  if r.resume && !r.enabled then
    { code := .usage
      readsPrior := false
      runsIdentity := false
      runsShard := false
      fetchesSources := false
      startsBuild := false
      writesResult := false
      writesMetrics := false
      writesSummary := false
      writesRunSummary := false
      printsWords := false
      word := ""
      separateDirs := false
      checksVersions := true
      attests := false
      holdsRotate := false }
  else if r.dry && r.resume then
    if r.identityMatch then
      { code := .ok
        readsPrior := true
        runsIdentity := true
        runsShard := r.shardConfigured
        fetchesSources := false
        startsBuild := false
        writesResult := false
        writesMetrics := false
        writesSummary := false
        writesRunSummary := false
        printsWords := true
        word := previewWord r.skipped
        separateDirs := true
        checksVersions := true
        attests := false
        holdsRotate := false }
    else
      { code := .refused
        readsPrior := true
        runsIdentity := true
        runsShard := false
        fetchesSources := false
        startsBuild := false
        writesResult := false
        writesMetrics := false
        writesSummary := false
        writesRunSummary := false
        printsWords := false
        word := ""
        separateDirs := true
        checksVersions := true
        attests := false
        holdsRotate := false }
  else if r.dry then
    { code := .ok
      readsPrior := false
      runsIdentity := false
      runsShard := false
      fetchesSources := false
      startsBuild := false
      writesResult := false
      writesMetrics := false
      writesSummary := false
      writesRunSummary := false
      printsWords := false
      word := ""
      separateDirs := false
      checksVersions := false
      attests := false
      holdsRotate := false }
  else if r.resume then
    if r.identityMatch then
      { code := .ok
        readsPrior := true
        runsIdentity := true
        runsShard := r.shardConfigured
        fetchesSources := true
        startsBuild := true
        writesResult := r.askResult
        writesMetrics := r.askMetrics
        writesSummary := r.askSummary
        writesRunSummary := true
        printsWords := false
        word := ""
        separateDirs := false
        checksVersions := true
        attests := r.attestOn
        holdsRotate := r.rotateOn }
    else
      { code := .refused
        readsPrior := true
        runsIdentity := true
        runsShard := false
        fetchesSources := false
        startsBuild := false
        writesResult := r.askResult
        writesMetrics := r.askMetrics
        writesSummary := r.askSummary
        writesRunSummary := true
        printsWords := false
        word := ""
        separateDirs := false
        checksVersions := true
        attests := r.attestOn
        holdsRotate := r.rotateOn }
  else
    { code := .ok
      readsPrior := false
      runsIdentity := r.enabled
      runsShard := r.shardConfigured
      fetchesSources := true
      startsBuild := true
      writesResult := r.askResult
      writesMetrics := r.askMetrics
      writesSummary := r.askSummary
      writesRunSummary := true
      printsWords := false
      word := ""
      separateDirs := false
      checksVersions := true
      attests := r.attestOn
      holdsRotate := r.rotateOn }

def req
    (dry resume enabled identityMatch skipped shard askR askM askS attest rotate : Bool) : Request :=
  { dry
    resume
    enabled
    identityMatch
    skipped
    shardConfigured := shard
    askResult := askR
    askMetrics := askM
    askSummary := askS
    attestOn := attest
    rotateOn := rotate }

def bools : List Bool := [false, true]

def previewEvery (p : Request → Bool) : Bool :=
  bools.all fun enabled =>
  bools.all fun identityMatch =>
  bools.all fun skipped =>
  bools.all fun shard =>
  bools.all fun askR =>
  bools.all fun askM =>
  bools.all fun askS =>
  bools.all fun attest =>
  bools.all fun rotate =>
    p (req true true enabled identityMatch skipped shard askR askM askS attest rotate)

def freshEvery (p : Request → Bool) : Bool :=
  bools.all fun enabled =>
  bools.all fun identityMatch =>
  bools.all fun skipped =>
  bools.all fun shard =>
  bools.all fun askR =>
  bools.all fun askM =>
  bools.all fun askS =>
  bools.all fun attest =>
  bools.all fun rotate =>
    p (req true false enabled identityMatch skipped shard askR askM askS attest rotate)

def liveEvery (p : Request → Bool) : Bool :=
  bools.all fun enabled =>
  bools.all fun identityMatch =>
  bools.all fun skipped =>
  bools.all fun shard =>
  bools.all fun askR =>
  bools.all fun askM =>
  bools.all fun askS =>
  bools.all fun attest =>
  bools.all fun rotate =>
    p (req false true enabled identityMatch skipped shard askR askM askS attest rotate)

def plainEvery (p : Request → Bool) : Bool :=
  bools.all fun enabled =>
  bools.all fun identityMatch =>
  bools.all fun skipped =>
  bools.all fun shard =>
  bools.all fun askR =>
  bools.all fun askM =>
  bools.all fun askS =>
  bools.all fun attest =>
  bools.all fun rotate =>
    p (req false false enabled identityMatch skipped shard askR askM askS attest rotate)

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

def countWord (units : List Bool) (want : Bool) : Nat :=
  (units.filter (· == want)).length

theorem two_units_partition :
    countWord [true, false] true = 1 ∧
      countWord [true, false] false = 1 ∧
        countWord [true, false] true + countWord [true, false] false = 2 := by
  decide

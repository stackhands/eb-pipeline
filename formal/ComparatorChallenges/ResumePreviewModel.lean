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

def scopeLogDir (root stamp target : String) (preview : Bool) : String :=
  if preview then root ++ "/" ++ stamp ++ "-resume-preview/" ++ target
  else root ++ "/" ++ stamp ++ "/" ++ target

def plannerShardDir (base runId : String) (preview : Bool) : String :=
  if preview then base ++ "/.resume-preview/" ++ runId ++ "-resume-preview" else base ++ "/" ++ runId

def requestedOomRuns : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

def quotaRequiresJobId : Mode → Bool
  | Mode.live => true
  | Mode.freshDry => false
  | Mode.preview => false

inductive Code where
  | ok
  | usage
  | refused
  deriving DecidableEq, BEq, Repr

def codeNat : Code → Nat
  | .ok => 0
  | .usage => 2
  | .refused => 78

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

def countWord (units : List Bool) (want : Bool) : Nat :=
  (units.filter (· == want)).length

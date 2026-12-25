/-
  Data invariants for pullUnit in zig/eb_pipeline.zig, unreportedPull in
  zig/run.zig, admittedFootprint in zig/plan.zig, and workerName,
  maskCores, affinityCores, allocationCores and allocationMem in zig/fill.zig.
-/

inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def pullDecision (pull shardPlan mixedRoles : Bool) : Decision :=
  if !pull then Decision.units
  else if !shardPlan then Decision.refused
  else if mixedRoles then Decision.refused
  else Decision.agent

theorem pull_without_shard_plan_is_refused (mixedRoles : Bool) :
    pullDecision true false mixedRoles = Decision.refused := by
  decide +revert

theorem cpu_prerequisites_are_refused :
    pullDecision true true true = Decision.refused := by
  decide +revert

theorem one_kind_of_node_is_pulled :
    pullDecision true true false = Decision.agent := by
  decide +revert

theorem without_pull_units_stay (shardPlan mixedRoles : Bool) :
    pullDecision false shardPlan mixedRoles = Decision.units := by
  decide +revert

inductive LineStatus where
  | finalized
  | elsewhere
  | agentFailed
  deriving DecidableEq, Repr

def unreportedPull (reported agentOk : Bool) : LineStatus :=
  if reported then LineStatus.finalized
  else if agentOk then LineStatus.elsewhere
  else LineStatus.agentFailed

theorem reported_line_is_finalized (agentOk : Bool) :
    unreportedPull true agentOk = LineStatus.finalized := by
  decide +revert

theorem unreported_line_of_a_clean_agent_is_elsewhere :
    unreportedPull false true = LineStatus.elsewhere := by
  decide +revert

theorem unreported_line_of_a_failed_agent_names_the_agent :
    unreportedPull false false = LineStatus.agentFailed := by
  decide +revert

def coreLimit : Nat := 4294967295

def boundedSeen (seen : Nat) : Nat :=
  min (max seen 1) coreLimit

def allocationCores (given slurm : Option Nat) (seen : Nat) : Nat :=
  match given with
  | some n => n
  | none =>
    match slurm with
    | some n => if 0 < n then n else boundedSeen seen
    | none => boundedSeen seen

theorem given_cores_are_kept :
    allocationCores (some 6) (some 12) 4 = 6 := by
  decide +revert

theorem slurm_cores_fill_absent_cores :
    allocationCores none (some 12) 4 = 12 ∧ allocationCores none (some 0) 4 = 4 := by
  decide +revert

def allocationMem (given slurm : Option Nat) : Option Nat :=
  match given with
  | some m => some m
  | none =>
    match slurm with
    | some m => if 0 < m then some m else none
    | none => none

theorem slurm_memory_fills_absent_memory :
    allocationMem none (some 2048) = some 2048 ∧ allocationMem none (some 0) = none := by
  decide +revert

theorem given_memory_is_kept :
    allocationMem (some 900) (some 2048) = some 900 := by
  decide +revert

theorem absent_cores_are_at_least_one :
    allocationCores none none 0 = 1 ∧ allocationCores none (some 0) 0 = 1 := by
  decide +revert

theorem absent_cores_fit_u32 :
    allocationCores none none coreLimit = coreLimit
      ∧ allocationCores none none (coreLimit + 1) = coreLimit
      ∧ allocationCores none (some 0) (coreLimit + 1) = coreLimit := by
  decide +revert

theorem given_zero_memory_is_kept :
    allocationMem (some 0) (some 2048) = some 0 := by
  decide +revert

def isAsciiAlnum (c : Char) : Bool :=
  decide (('0' ≤ c ∧ c ≤ '9') ∨ ('A' ≤ c ∧ c ≤ 'Z') ∨ ('a' ≤ c ∧ c ≤ 'z'))

def isPlain (c : Char) : Bool :=
  isAsciiAlnum c || c == '.' || c == '_' || c == '-'

def stemOf (raw : List Char) : List Char :=
  raw.map fun c => if isPlain c then c else '_'

def workerName (raw : List Char) : List Char :=
  let cleaned := stemOf raw
  let named :=
    match cleaned with
    | [] => ['n']
    | c :: _ => if isAsciiAlnum c then cleaned else 'n' :: cleaned
  named.take 64

def pullWorker (pull : Bool) (raw : List Char) : Decision :=
  if pull && workerName raw != raw then Decision.refused else Decision.agent

def idPlus : List Char := "pr-1234.rome+gpu".toList
def idColon : List Char := "pr-1234.rome:gpu".toList
def idAt : List Char := "pr-1234.rome@gpu".toList
def idUnder : List Char := "pr-1234.rome_gpu".toList

theorem rewritten_run_id_is_refused :
    workerName idPlus = idUnder
      ∧ workerName idColon = idUnder
      ∧ workerName idAt = idUnder
      ∧ workerName idUnder = idUnder
      ∧ workerName (List.replicate 65 'a') = List.replicate 64 'a'
      ∧ workerName "run/7-cpu".toList = "run_7-cpu".toList
      ∧ workerName "/x".toList = "n_x".toList
      ∧ workerName (List.replicate 64 'a') = List.replicate 64 'a'
      ∧ workerName idPlus != idPlus
      ∧ pullWorker true idPlus = Decision.refused
      ∧ pullWorker true idColon = Decision.refused
      ∧ pullWorker true idAt = Decision.refused
      ∧ pullWorker true (List.replicate 65 'a') = Decision.refused
      ∧ pullWorker true idUnder = Decision.agent
      ∧ pullWorker true (List.replicate 64 'a') = Decision.agent
      ∧ pullWorker false idPlus = Decision.agent := by
  decide +revert

def u64Max : Nat := 2 ^ 64 - 1

def satAdd (a b : Nat) : Nat :=
  if a + b ≤ u64Max then a + b else u64Max

def satMul (a b : Nat) : Nat :=
  if a * b ≤ u64Max then a * b else u64Max

structure PulledFoot where
  footprint : Option Nat
  missing : Nat

def pullFootprints (parts : List (Option Nat)) : PulledFoot :=
  parts.foldl (fun acc part =>
    match part with
    | some f => { acc with footprint := some (satAdd (acc.footprint.getD 0) f) }
    | none => { acc with missing := acc.missing + 1 })
    { footprint := none, missing := 0 }

def admittedFootprint (unit : PulledFoot) (default : Option Nat) : Nat :=
  let d := default.getD 0
  if unit.footprint.isNone && unit.missing == 0 then d
  else satAdd (unit.footprint.getD 0) (satMul d unit.missing)

theorem pulled_footprint_is_the_sum :
    admittedFootprint (pullFootprints [some 111, some 222]) (some 10) = 333
      ∧ admittedFootprint (pullFootprints [some 111, none]) (some 10) = 121
      ∧ admittedFootprint (pullFootprints [none, none]) (some 10) = 20
      ∧ admittedFootprint { footprint := none, missing := 0 } (some 10) = 10
      ∧ admittedFootprint { footprint := none, missing := 0 } none = 0
      ∧ admittedFootprint (pullFootprints [some u64Max, some 1]) (some 10) = u64Max
      ∧ admittedFootprint (pullFootprints [some 1, some 2]) (some 10) = 3
      ∧ admittedFootprint (pullFootprints [some 2, some 3]) (some 10) = 5 := by
  decide +revert

def popCount : List Bool → Nat
  | [] => 0
  | b :: rest => (if b then 1 else 0) + popCount rest

def maskCores (words : List (List Bool)) : Nat :=
  words.foldl (fun acc w => acc + popCount w) 0

def affinityCores (got : Option (List (List Bool))) : Nat :=
  match got with
  | none => 1
  | some words => maskCores words

def fullWord : List Bool := List.replicate 64 true

def fullMask : List (List Bool) := List.replicate 16 fullWord

def almostMask : List (List Bool) :=
  (false :: List.replicate 63 true) :: List.replicate 15 fullWord

theorem full_affinity_mask_is_counted :
    affinityCores (some fullMask) = 1024
      ∧ affinityCores (some almostMask) = 1023
      ∧ affinityCores none = 1
      ∧ maskCores [[true, true]] = 2
      ∧ maskCores [[true]] = 1
      ∧ maskCores [[false]] = 0
      ∧ maskCores [[]] = 0 := by
  decide +revert

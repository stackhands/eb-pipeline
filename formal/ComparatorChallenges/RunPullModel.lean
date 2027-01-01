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

inductive LineStatus where
  | finalized
  | elsewhere
  | agentFailed
  deriving DecidableEq, Repr

def unreportedPull (reported agentOk : Bool) : LineStatus :=
  if reported then LineStatus.finalized
  else if agentOk then LineStatus.elsewhere
  else LineStatus.agentFailed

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

def allocationMem (given slurm : Option Nat) : Option Nat :=
  match given with
  | some m => some m
  | none =>
    match slurm with
    | some m => if 0 < m then some m else none
    | none => none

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

/-
  Data invariants for differingPackages, compareRuns, narrowComparable and loadComparable in zig/summary.zig.
  cmdStatus in zig/eb_pipeline.zig passes --compare to compareRuns.
-/

inductive PkgStatus where
  | success
  | failed
  | pending
  | absent
  deriving DecidableEq, Repr

structure Pkg where
  ident : Nat
  status : PkgStatus
  deriving DecidableEq, Repr

def lookup (pkgs : List Pkg) (ident : Nat) : PkgStatus :=
  match pkgs.find? (fun p => p.ident == ident) with
  | some p => p.status
  | none => PkgStatus.absent

def idsOf (pkgs : List Pkg) : List Nat :=
  pkgs.foldl (fun acc p => if acc.contains p.ident then acc else acc ++ [p.ident]) []

def differing (left right : List Pkg) : List Nat :=
  (idsOf (left ++ right)).filter fun ident => lookup left ident != lookup right ident

def sample : List Pkg :=
  [ ⟨1, PkgStatus.failed⟩
  , ⟨2, PkgStatus.success⟩
  , ⟨3, PkgStatus.pending⟩ ]

def changed : List Pkg :=
  [ ⟨1, PkgStatus.success⟩
  , ⟨2, PkgStatus.success⟩
  , ⟨3, PkgStatus.pending⟩ ]

/- A greater value is a newer `YYYYMMDD_HHMMSS` log stamp.
   compareRuns calls selectedRuns with last = 1 and problems_only = false.
-/
def newestStamp (stamps : List Nat) : Option Nat :=
  stamps.foldl (fun best s => some (match best with | none => s | some b => max b s)) none

structure Flags where
  last : Nat
  problems : Bool
  lines : Bool
  deriving DecidableEq, Repr

/- cmdStatus returns on --compare before --last, --problems-only and --lines reach selectedRuns.
-/
def comparedRuns (stamps : List Nat) (named : Nat) (_flags : Flags) : Option (Nat × Nat) :=
  match newestStamp stamps with
  | none => none
  | some n => some (n, named)

/- compareRuns calls selectedRuns before narrowComparable and loadComparable, so a missing target stays on that stamp.
-/
structure RunTarget where
  hasDir : Bool
  hasEntry : Bool
  deriving DecidableEq, Repr

inductive TargetMiss where
  | none
  | directory
  | entry
  deriving DecidableEq, Repr

def missOf (run : RunTarget) : TargetMiss :=
  if !run.hasDir then .directory
  else if !run.hasEntry then .entry
  else .none

def compareTarget (newest named : Nat) (left right : RunTarget) : (Nat × Nat) × TargetMiss :=
  let miss := missOf left
  let outcome := if miss = .none then missOf right else miss
  ((newest, named), outcome)

inductive MissingReport where
  | unnamed
  | named (stamp : Nat)
  deriving DecidableEq, Repr

def loadComparableMissing (stamp : Nat) : MissingReport :=
  .named stamp

/- compareRuns prefixes the newest run's missing summary with that run's stamp.
   loadComparable reports the named run.
-/
def compareMissing (newest named : Nat) (newestHasSummary namedHasSummary : Bool) : Option MissingReport :=
  if !newestHasSummary then some (.named newest)
  else if !namedHasSummary then some (loadComparableMissing named)
  else none

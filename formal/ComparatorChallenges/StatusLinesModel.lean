inductive Status where
  | success
  | failed
  | pending
  | refused
  | skipped
  | interrupted
  deriving DecidableEq, Repr

structure Pkg where
  easy : Nat
  status : Status
  log : Nat
  deriving DecidableEq, Repr

def unfinished (s : Status) : Bool :=
  s != Status.success

def lineOf (p : Pkg) : Nat × Status × Nat :=
  (p.easy, p.status, p.log)

def linesOf (pkgs : List Pkg) (flag : Bool) : List (Nat × Status × Nat) :=
  if flag then (pkgs.filter fun p => unfinished p.status).map lineOf else []

def sample : List Pkg :=
  [ ⟨1, Status.failed, 10⟩
  , ⟨2, Status.success, 11⟩
  , ⟨3, Status.pending, 12⟩
  , ⟨4, Status.refused, 13⟩
  , ⟨5, Status.skipped, 14⟩
  , ⟨6, Status.interrupted, 15⟩ ]

inductive View where
  | missing
  | shown (pkgs : List Pkg)
  deriving DecidableEq, Repr

def textLines (v : View) (flag : Bool) : List (Nat × Status × Nat) :=
  match v with
  | View.missing => []
  | View.shown pkgs => linesOf pkgs flag

def jsonDocs (_flag : Bool) : Nat :=
  1

def jsonLines (pkgs : List Pkg) (flag : Bool) : List Pkg :=
  if flag then pkgs.filter fun p => unfinished p.status else pkgs

inductive Run where
  | ok (code : Nat)
  | unreadable
  deriving DecidableEq, Repr

def runProblem : Run → Bool
  | Run.unreadable => true
  | Run.ok code => code != 0

def takeRuns (runs : List Run) (last : Nat) (problems _lines : Bool) : List Run :=
  let kept := if problems then runs.filter runProblem else runs
  kept.take last

structure Tgt where
  name : Nat
  pkgs : List Pkg
  deriving DecidableEq, Repr

def linesFor (tgts : List Tgt) (want : Option Nat) (flag : Bool) : List (Nat × Status × Nat) :=
  let chosen := match want with
    | none => tgts
    | some n => tgts.filter fun t => t.name == n
  if flag then
    ((chosen.map fun t => t.pkgs).flatten.filter fun p => unfinished p.status).map lineOf
  else
    []

def twoTargets : List Tgt :=
  [ ⟨1, sample⟩
  , ⟨2, [⟨7, Status.success, 70⟩, ⟨8, Status.failed, 80⟩]⟩ ]

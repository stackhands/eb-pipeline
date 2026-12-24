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

def lineOf (p : Pkg) : Nat × Status × Nat :=
  (p.easy, p.status, p.log)

def sample : List Pkg :=
  [ ⟨1, Status.failed, 10⟩
  , ⟨2, Status.success, 11⟩
  , ⟨3, Status.pending, 12⟩
  , ⟨4, Status.refused, 13⟩
  , ⟨5, Status.skipped, 14⟩
  , ⟨6, Status.interrupted, 15⟩ ]

def unfinished (s : Status) : Bool :=
  s != Status.success

def linesOf (pkgs : List Pkg) (flag : Bool) : List (Nat × Status × Nat) :=
  if flag then (pkgs.filter fun p => unfinished p.status).map lineOf else []

structure Tgt where
  name : Nat
  pkgs : List Pkg
  deriving DecidableEq, Repr

def linesFor (tgts : List Tgt) (_want : Option Nat) (flag : Bool) : List (Nat × Status × Nat) :=
  if flag then
    ((tgts.map fun t => t.pkgs).flatten.filter fun p => unfinished p.status).map lineOf
  else
    []

def twoTargets : List Tgt :=
  [ ⟨1, sample⟩
  , ⟨2, [⟨7, Status.success, 70⟩, ⟨8, Status.failed, 80⟩]⟩ ]

theorem target_lines_stay_on_that_target :
    linesFor twoTargets (some 2) true = [(8, Status.failed, 80)] ∧
      linesFor twoTargets (some 1) true = linesOf sample true ∧
        linesFor twoTargets none false = [] := by
  decide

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

def jsonLines (pkgs : List Pkg) (flag : Bool) : List Pkg :=
  if flag then pkgs.filter fun p => unfinished p.status else []

theorem json_without_lines_keeps_every_package :
    jsonLines sample false = sample := by
  decide

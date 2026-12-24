/-
  Data invariants for unfinishedStatus, selectedRuns, statusTextWith and statusJsonWith in zig/summary.zig.
-/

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

theorem success_is_not_a_line :
    unfinished Status.success = false := by
  decide

theorem other_statuses_are_lines :
    unfinished Status.failed = true ∧
      unfinished Status.pending = true ∧
        unfinished Status.refused = true ∧
          unfinished Status.skipped = true ∧
            unfinished Status.interrupted = true := by
  decide

theorem lines_keep_package_order :
    linesOf sample true =
      [ (1, Status.failed, 10)
      , (3, Status.pending, 12)
      , (4, Status.refused, 13)
      , (5, Status.skipped, 14)
      , (6, Status.interrupted, 15) ] := by
  decide

theorem plain_text_has_no_package_lines :
    linesOf sample false = [] := by
  decide

inductive View where
  | missing
  | shown (pkgs : List Pkg)
  deriving DecidableEq, Repr

def textLines (v : View) (flag : Bool) : List (Nat × Status × Nat) :=
  match v with
  | View.missing => []
  | View.shown pkgs => linesOf pkgs flag

theorem unreadable_summary_has_no_package_lines :
    textLines View.missing true = [] ∧ textLines View.missing false = [] := by
  decide

def jsonDocs (_flag : Bool) : Nat :=
  1

theorem json_stays_one_document :
    jsonDocs true = 1 ∧ jsonDocs false = 1 := by
  decide

def jsonLines (pkgs : List Pkg) (flag : Bool) : List Pkg :=
  if flag then pkgs.filter fun p => unfinished p.status else pkgs

theorem json_lines_are_the_unfinished_packages :
    (jsonLines sample true).map lineOf = linesOf sample true := by
  decide

theorem json_without_lines_keeps_every_package :
    jsonLines sample false = sample := by
  decide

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

theorem unreadable_run_is_a_problem :
    runProblem Run.unreadable = true ∧ runProblem (Run.ok 0) = false := by
  decide

theorem selection_ignores_lines :
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true true =
      takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 2 true false ∧
    takeRuns [Run.ok 0, Run.unreadable, Run.ok 1] 3 false true =
      [Run.ok 0, Run.unreadable, Run.ok 1] := by
  decide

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

theorem target_lines_stay_on_that_target :
    linesFor twoTargets (some 2) true = [(8, Status.failed, 80)] ∧
      linesFor twoTargets (some 1) true = linesOf sample true ∧
        linesFor twoTargets none false = [] := by
  decide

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

theorem a_run_compared_with_itself_reports_no_differing_package :
    differing sample sample = [] := by
  decide

theorem a_changed_status_is_a_differing_package :
    differing sample changed = [1] := by
  decide

theorem a_package_only_one_run_has_differs :
    differing sample [⟨2, PkgStatus.success⟩] = [1, 3] := by
  decide

theorem a_list_compared_with_itself_reports_no_differing_package (pkgs : List Pkg) :
    differing pkgs pkgs = [] := by
  unfold differing
  rw [List.filter_eq_nil_iff]
  intro ident _
  simp

/- A greater value is a newer `YYYYMMDD_HHMMSS` log stamp.
   compareRuns calls selectedRuns with last = 1 and problems_only = false.
-/
def newestStamp (stamps : List Nat) : Option Nat :=
  stamps.foldl (fun best s => some (match best with | none => s | some b => max b s)) none

theorem newest_run_is_the_greatest_stamp :
    newestStamp [20260101, 20260103, 20260102] = some 20260103 := by
  decide

theorem empty_log_root_has_no_newest :
    newestStamp [] = none := by
  decide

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

theorem flags_keep_the_newest_and_the_named_run :
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨10, true, true⟩ =
      some (20260103, 20260101) ∧
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨1, false, false⟩ =
      comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨2, true, true⟩ := by
  decide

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

theorem target_does_not_replace_the_newest_stamp :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
      ((20260103, 20260101), .directory) := by
  decide

theorem a_compared_run_with_no_directory_is_refused :
    compareTarget 20260103 20260101 ⟨false, true⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .directory) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨false, true⟩ =
        ((20260103, 20260101), .directory) := by
  decide

theorem a_compared_summary_with_no_entry_is_refused :
    compareTarget 20260103 20260101 ⟨true, false⟩ ⟨true, true⟩ =
        ((20260103, 20260101), .entry) ∧
      compareTarget 20260103 20260101 ⟨true, true⟩ ⟨true, false⟩ =
        ((20260103, 20260101), .entry) := by
  decide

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

theorem a_missing_summary_names_the_run_that_lacks_it :
    compareMissing 20260103 20260101 false true = some (.named 20260103) ∧
      compareMissing 20260103 20260101 true false = some (.named 20260101) ∧
      compareMissing 20260103 20260101 true true = none := by
  decide

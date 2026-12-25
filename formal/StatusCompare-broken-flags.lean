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
def leastStamp (stamps : List Nat) : Option Nat :=
  stamps.foldl (fun best s => some (match best with | none => s | some b => min b s)) none

def comparedRuns (stamps : List Nat) (named : Nat) (flags : Flags) : Option (Nat × Nat) :=
  match (if flags.problems || flags.lines || flags.last != 1 then leastStamp stamps else newestStamp stamps) with
  | none => none
  | some n => some (n, named)

theorem flags_keep_the_newest_and_the_named_run :
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨10, true, true⟩ =
      some (20260103, 20260101) ∧
    comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨1, false, false⟩ =
      comparedRuns [20260101, 20260103, 20260102] 20260101 ⟨2, true, true⟩ := by
  decide

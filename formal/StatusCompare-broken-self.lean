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
  idsOf (left ++ right)

def sample : List Pkg :=
  [ ⟨1, PkgStatus.failed⟩
  , ⟨2, PkgStatus.success⟩
  , ⟨3, PkgStatus.pending⟩ ]

theorem a_run_compared_with_itself_reports_no_differing_package :
    differing sample sample = [] := by
  decide

theorem a_list_compared_with_itself_reports_no_differing_package (pkgs : List Pkg) :
    differing pkgs pkgs = [] := by
  unfold differing
  rw [List.filter_eq_nil_iff]
  intro ident _
  simp

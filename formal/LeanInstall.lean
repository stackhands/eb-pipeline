/-
  Data invariants for the formal step and addListingLean in build.zig.
-/

inductive Install where
  | pending
  | running
  | ok
  | failed
  deriving DecidableEq, Repr

def proofMayStart (install : Install) : Bool :=
  match install with
  | Install.ok => true
  | Install.pending => false
  | Install.running => false
  | Install.failed => false

theorem pending_install_holds_proofs :
    proofMayStart Install.pending = false := by
  rfl

theorem running_install_holds_proofs :
    proofMayStart Install.running = false := by
  rfl

theorem failed_install_holds_proofs :
    proofMayStart Install.failed = false := by
  rfl

theorem finished_install_releases_proofs :
    proofMayStart Install.ok = true := by
  rfl

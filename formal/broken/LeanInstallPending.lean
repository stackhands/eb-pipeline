inductive Install where
  | pending
  | running
  | ok
  | failed
  deriving DecidableEq, Repr

def proofMayStart (install : Install) : Bool :=
  match install with
  | Install.ok => true
  | Install.pending => true
  | Install.running => false
  | Install.failed => false

theorem pending_install_holds_proofs :
    proofMayStart Install.pending = false := by
  rfl

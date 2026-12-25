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
  | Install.failed => true

theorem failed_install_holds_proofs :
    proofMayStart Install.failed = false := by
  rfl

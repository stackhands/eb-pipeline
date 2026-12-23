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
  | Install.running => true
  | Install.failed => false

theorem running_install_holds_proofs :
    proofMayStart Install.running = false := by
  rfl

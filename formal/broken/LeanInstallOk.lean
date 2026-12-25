inductive Install where
  | pending
  | running
  | ok
  | failed
  deriving DecidableEq, Repr

def proofMayStart (install : Install) : Bool :=
  match install with
  | Install.ok => false
  | Install.pending => false
  | Install.running => false
  | Install.failed => false

theorem finished_install_releases_proofs :
    proofMayStart Install.ok = true := by
  rfl

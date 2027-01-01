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

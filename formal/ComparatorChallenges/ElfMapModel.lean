/-
  Data invariants for walk and parse in zig/elf_check.zig.
-/
def mappingLeft (_held _bytes : Nat) : Nat := 0

def mappingsLeft : Nat → List Nat → Nat
  | held, [] => held
  | held, n :: rest => mappingsLeft (mappingLeft held n) rest

inductive HeaderKind where
  | interp
  | dynamic
  | other
  deriving DecidableEq, Repr

def countKind (k : HeaderKind) (hs : List HeaderKind) : Nat :=
  (hs.filter (fun h => h == k)).length

def headersAccepted (hs : List HeaderKind) : Bool :=
  decide (countKind .interp hs ≤ 1) && decide (countKind .dynamic hs ≤ 1)

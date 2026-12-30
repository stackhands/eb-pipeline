/-
  Data invariants for listingKeeps in zig/summary.zig.
-/

inductive DirType where
  | dir
  | reg
  | lnk
  | unknown
  deriving DecidableEq, Repr

def keepsName (listed : DirType) (statedIsDir : Bool) (statFailed : Bool) : Bool :=
  match listed with
  | DirType.dir => true
  | DirType.unknown => !statFailed && statedIsDir
  | _ => false

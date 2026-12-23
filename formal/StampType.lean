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

theorem listed_directory_stays (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.dir statedIsDir statFailed = true := by
  rfl

theorem listed_file_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.reg statedIsDir statFailed = false := by
  rfl

theorem listed_link_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.lnk statedIsDir statFailed = false := by
  rfl

theorem unknown_uses_stat (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir false = statedIsDir := by
  rfl

theorem unknown_stat_failure (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir true = false := by
  rfl

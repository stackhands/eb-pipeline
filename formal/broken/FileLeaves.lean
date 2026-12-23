inductive DirType where
  | dir
  | reg
  | lnk
  | unknown
  deriving DecidableEq, Repr

def keepsName (listed : DirType) (statedIsDir : Bool) (statFailed : Bool) : Bool :=
  match listed with
  | DirType.dir => true
  | DirType.reg => true
  | DirType.unknown => !statFailed && statedIsDir
  | _ => false

theorem listed_file_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.reg statedIsDir statFailed = false := by
  rfl

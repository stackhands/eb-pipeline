inductive DirType where
  | dir
  | reg
  | lnk
  | unknown
  deriving DecidableEq, Repr

def keepsName (listed : DirType) (statedIsDir : Bool) (statFailed : Bool) : Bool :=
  match listed with
  | DirType.dir => true
  | DirType.lnk => true
  | DirType.unknown => !statFailed && statedIsDir
  | _ => false

theorem listed_link_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.lnk statedIsDir statFailed = false := by
  rfl

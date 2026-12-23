inductive DirType where
  | dir
  | reg
  | lnk
  | unknown
  deriving DecidableEq, Repr

def keepsName (listed : DirType) (statedIsDir : Bool) (statFailed : Bool) : Bool :=
  match listed with
  | DirType.dir => true
  | DirType.unknown => false && statedIsDir && statFailed
  | _ => false

theorem unknown_uses_stat (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir false = statedIsDir := by
  rfl

inductive DirType where
  | dir
  | reg
  | lnk
  | unknown
  deriving DecidableEq, Repr

def keepsName (listed : DirType) (statedIsDir : Bool) (statFailed : Bool) : Bool :=
  match listed with
  | DirType.dir => true
  | DirType.unknown => statedIsDir || (statFailed && false)
  | _ => false

theorem unknown_stat_failure (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir true = false := by
  rfl

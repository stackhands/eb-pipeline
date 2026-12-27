inductive HeaderKind where
  | interp
  | dynamic
  | other
  deriving DecidableEq, Repr

def countKind (k : HeaderKind) (hs : List HeaderKind) : Nat :=
  (hs.filter (fun h => h == k)).length

def headersAccepted (hs : List HeaderKind) : Bool :=
  decide (countKind .dynamic hs ≤ 1)

theorem second_interpreter_is_refused :
    headersAccepted [.interp, .other, .interp] = false := by
  decide

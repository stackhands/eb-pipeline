inductive HeaderKind where
  | interp
  | dynamic
  | other
  deriving DecidableEq, Repr

def countKind (k : HeaderKind) (hs : List HeaderKind) : Nat :=
  (hs.filter (fun h => h == k)).length

def headersAccepted (hs : List HeaderKind) : Bool :=
  decide (countKind .interp hs ≤ 1)

theorem second_dynamic_is_refused :
    headersAccepted [.dynamic, .dynamic] = false := by
  decide

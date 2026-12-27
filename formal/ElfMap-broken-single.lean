inductive HeaderKind where
  | interp
  | dynamic
  | other
  deriving DecidableEq, Repr

def countKind (k : HeaderKind) (hs : List HeaderKind) : Nat :=
  (hs.filter (fun h => h == k)).length

def headersAccepted (hs : List HeaderKind) : Bool :=
  decide (countKind .interp hs = 0) && decide (countKind .dynamic hs ≤ 1)

theorem one_of_each_header_is_accepted :
    headersAccepted [.interp, .dynamic, .other] = true := by
  decide

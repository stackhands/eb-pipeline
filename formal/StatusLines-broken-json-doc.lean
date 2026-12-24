
def jsonDocs (flag : Bool) : Nat :=
  if flag then 2 else 1

theorem json_stays_one_document :
    jsonDocs true = 1 ∧ jsonDocs false = 1 := by
  decide

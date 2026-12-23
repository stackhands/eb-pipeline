def has (c : Int) : List Int → Bool
  | [] => false
  | x :: xs => x == c || has c xs

def combinedLastSignal (codes : List Int) : Int :=
  if has 143 codes then 143
  else if has 130 codes then 130
  else 1

theorem sigint_wins :
    combinedLastSignal [130, 143] = 130 := by
  decide

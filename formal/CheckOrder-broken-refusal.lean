def has (c : Int) : List Int → Bool
  | [] => false
  | x :: xs => x == c || has c xs

def combinedOtherFirst (codes : List Int) : Int :=
  if has 130 codes then 130
  else if has 143 codes then 143
  else if has 2 codes then 2
  else if has 1 codes then 1
  else if has 4 codes then 4
  else if has 78 codes then 78
  else 1

theorem refusal_before_other :
    combinedOtherFirst [78, 4] = 78 := by
  decide

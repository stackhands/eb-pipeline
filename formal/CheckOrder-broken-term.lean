def has (c : Int) : List Int → Bool
  | [] => false
  | x :: xs => x == c || has c xs

def combinedUsageFirst (codes : List Int) : Int :=
  if has 130 codes then 130
  else if has 2 codes then 2
  else if has 143 codes then 143
  else 1

theorem term_when_no_interrupt :
    combinedUsageFirst [143, 2] = 143 := by
  decide

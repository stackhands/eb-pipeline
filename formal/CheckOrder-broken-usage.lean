def has (c : Int) : List Int → Bool
  | [] => false
  | x :: xs => x == c || has c xs

def combinedFailureFirst (codes : List Int) : Int :=
  if has 130 codes then 130
  else if has 143 codes then 143
  else if has 1 codes then 1
  else if has 2 codes then 2
  else 1

theorem usage_before_failure :
    combinedFailureFirst [2, 1] = 2 := by
  decide

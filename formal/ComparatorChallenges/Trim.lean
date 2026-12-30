import ComparatorChallenges.Model

theorem trim_keeps_invalid_tail (x y z : Octet) :
    keepsInvalid [x] = true ∧ keepsInvalid [x, y] = true ∧ keepsInvalid [x, y, z] = true := by
  cases z <;> cases y <;> cases x <;> decide

theorem trim_drops_trailing_whitespace (x y : Octet) (w : Space) :
    trimTail ([x, y] ++ spaceBytes w) = trimTail [x, y] := by
  cases w <;> cases y <;> cases x <;> decide

import ComparatorChallenges.Model

/-
  Trusted statements for Trim.
  The solution module FuzzInputs proves these statements.
-/

theorem trim_keeps_invalid_tail (x y z : Octet) :
    keepsInvalid [x] = true ∧ keepsInvalid [x, y] = true ∧ keepsInvalid [x, y, z] = true := by
  sorry

theorem trim_drops_trailing_whitespace (x y : Octet) (w : Space) :
    trimTail ([x, y] ++ spaceBytes w) = trimTail [x, y] := by
  sorry

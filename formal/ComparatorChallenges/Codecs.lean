import ComparatorChallenges.Model

/-
  Trusted statements for Codecs.
  The solution module FuzzInputs proves these statements.
-/

theorem json_string_round_trip (x y z : Byte) :
    readJson (writeJson [x, y, z]) = [x, y, z] := by
  sorry

theorem hex_round_trip (x y : Nibble) :
    fromHex [hexChar x, hexChar y] = some [x, y] ∧ fromHex [.upper, hexChar y] = none := by
  sorry

theorem report_exit_fits (c : Code) :
    (readExit c).isSome = true → fitsI32 c = true := by
  sorry

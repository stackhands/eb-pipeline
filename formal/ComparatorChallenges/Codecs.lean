import ComparatorChallenges.Model

theorem json_string_round_trip (x y z : Byte) :
    readJson (writeJson [x, y, z]) = [x, y, z] := by
  cases z <;> cases y <;> cases x <;> decide

theorem hex_round_trip (x y : Nibble) :
    fromHex [hexChar x, hexChar y] = some [x, y] ∧ fromHex [.upper, hexChar y] = none := by
  cases y <;> cases x <;> decide

theorem report_exit_fits (c : Code) :
    (readExit c).isSome = true → fitsI32 c = true := by
  cases c <;> decide

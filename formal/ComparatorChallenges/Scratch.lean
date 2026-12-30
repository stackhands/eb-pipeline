import ComparatorChallenges.Model

theorem scratch_gate_stays_inside (nul absolute : Bool) (x y z : Part) :
    gate true ⟨nul, absolute, [x, y, z]⟩ = true → leaves ⟨nul, absolute, [x, y, z]⟩ = false := by
  cases z <;> cases y <;> cases x <;> cases absolute <;> cases nul <;> decide

theorem scratch_gate_refuses_link (x y z : Part) :
    hasLink [x, y, z] = true → gate true ⟨false, false, [x, y, z]⟩ = false := by
  cases z <;> cases y <;> cases x <;> decide

theorem manifest_absolute_directory_refused (x y z : Part) :
    gate true ⟨false, true, [x, y, z]⟩ = false := by
  cases z <;> cases y <;> cases x <;> decide

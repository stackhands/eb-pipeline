import ComparatorChallenges.Model

/-
  Trusted statements for Leaks.
  The solution module FuzzInputs proves these statements.
-/

theorem rejected_item_releases_argv (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).argv = .released := by
  sorry

theorem rejected_item_releases_env (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).env = .released := by
  sorry

theorem accepted_item_hands_over (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .accepted →
      (argvOwned [x, y, z] = true → (itemModel [x, y, z] e).argv = .handed) ∧
      (envOwned e = true → (itemModel [x, y, z] e).env = .handed) := by
  sorry

theorem digest_releases_log_text (l h : FileRead) (c : LogCount) :
    (digestModel l c h).logText = .released := by
  sorry

theorem digest_releases_hash_file (l h : FileRead) (c : LogCount) :
    (digestModel l c h).hashFile = .released := by
  sorry

theorem digest_releases_os_error (l h : FileRead) (c : LogCount) :
    (digestModel l c h).osError = .released := by
  sorry

theorem digest_hands_result (l h : FileRead) (c : LogCount) :
    (digestModel l c h).result = .handed := by
  sorry

theorem duplicate_env_releases_spare_key (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).spareKey = .released := by
  sorry

theorem duplicate_env_releases_replaced_value (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).replacedVal = .released := by
  sorry

theorem duplicate_env_keeps_latest (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).latest = v2 := by
  sorry

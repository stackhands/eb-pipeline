import ComparatorChallenges.Model

theorem rejected_item_releases_argv (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).argv = .released := by
  cases e <;> cases z <;> cases y <;> cases x <;> decide

theorem rejected_item_releases_env (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).env = .released := by
  cases e <;> cases z <;> cases y <;> cases x <;> decide

theorem accepted_item_hands_over (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .accepted →
      (argvOwned [x, y, z] = true → (itemModel [x, y, z] e).argv = .handed) ∧
      (envOwned e = true → (itemModel [x, y, z] e).env = .handed) := by
  cases e <;> cases z <;> cases y <;> cases x <;> decide

theorem digest_releases_log_text (l h : FileRead) (c : LogCount) :
    (digestModel l c h).logText = .released := by
  cases c <;> cases h <;> cases l <;> decide

theorem digest_releases_hash_file (l h : FileRead) (c : LogCount) :
    (digestModel l c h).hashFile = .released := by
  cases c <;> cases h <;> cases l <;> decide

theorem digest_releases_os_error (l h : FileRead) (c : LogCount) :
    (digestModel l c h).osError = .released := by
  cases c <;> cases h <;> cases l <;> decide

theorem digest_hands_result (l h : FileRead) (c : LogCount) :
    (digestModel l c h).result = .handed := by
  cases c <;> cases h <;> cases l <;> decide

theorem duplicate_env_releases_spare_key (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).spareKey = .released := by
  cases v2 <;> cases v1 <;> cases k2 <;> cases k1 <;> decide

theorem duplicate_env_releases_replaced_value (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).replacedVal = .released := by
  cases v2 <;> cases v1 <;> cases k2 <;> cases k1 <;> decide

theorem duplicate_env_keeps_latest (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).latest = v2 := by
  cases v2 <;> cases v1 <;> cases k2 <;> cases k1 <;> decide

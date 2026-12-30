/-
  Data invariants for secretName, secretValue, dropSecrets, droppedValue and addChange in zig/env_diff.zig and cmdRunInner in zig/eb_pipeline.zig.
-/
import ComparatorChallenges.DroppedEnvModel

theorem dropped_secret_is_withheld :
    droppedValue [] ⟨.githubToken, ⟨.plain, 1⟩⟩ = none ∧ droppedValue [] ⟨.pythonpath, ⟨.userinfo, 1⟩⟩ = none := by
  decide

theorem dropped_plain_value_is_printed :
    droppedValue [] ⟨.pythonpath, ⟨.plain, 1⟩⟩ = some ⟨.plain, 1⟩ := by
  decide

theorem dropped_copy_of_a_secret_is_withheld :
    warnings sampleEnv = [some ⟨.plain, 1⟩, none, none, none] := by
  decide

theorem warning_agrees_with_env_diff :
    sampleEnv.map (droppedValue (dropSecrets sampleEnv)) = sampleEnv.map (diffBefore (dropSecrets sampleEnv)) := by
  decide

theorem github_prefixes_mark_a_value :
    [Mark.ghs, .ghu, .ghr, .ghp, .plain].map secretValue = [true, true, true, true, false] ∧ droppedValue [] ⟨.pythonpath, ⟨.ghr, 1⟩⟩ = none := by
  decide

theorem mysql_pwd_is_a_secret_name :
    secretName .mysqlPwd = true ∧ droppedValue [] ⟨.mysqlPwd, ⟨.plain, 1⟩⟩ = none := by
  decide

theorem pwd_and_oldpwd_stay_plain :
    [VarName.pwd, .oldpwd].map secretName = [false, false] ∧ droppedValue [] ⟨.pwd, ⟨.plain, 1⟩⟩ = some ⟨.plain, 1⟩ := by
  decide

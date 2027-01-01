/-
  Environment changes for secretName, hasUserinfo, diff, setDiff, record and writeJson in zig/env_diff.zig, runResultToJson in zig/run.zig and cmdRun in zig/eb_pipeline.zig.
-/
import ComparatorChallenges.EnvDiffModel

theorem diff_lists_exactly_the_changed_names :
    (diff sample).map (fun c => c.name) = [1, 2, 3, 4] := by
  decide

theorem unchanged_names_are_absent :
    diff [(Var.mk 0 (some 1) (some 1) false), (Var.mk 5 (some 7) (some 7) true), (Var.mk 6 none none false)] = [] := by
  decide

theorem plain_changes_keep_both_values :
    (diff sample).take 3 = [(Change.mk 1 (some 1) (some 2) false), (Change.mk 2 none (some 3) false), (Change.mk 3 (some 4) none false)] := by
  decide

theorem secret_values_are_withheld :
    (diff sample).filter (fun c => c.withheld) = [(Change.mk 4 none none true)] ∧ (diff sample).all (fun c => !c.withheld || (c.before.isNone && c.after.isNone)) = true := by
  decide

theorem plain_result_has_no_env_diff :
    result false sample = none ∧ result true sample = some (diff sample) := by
  decide

theorem env_diff_needs_a_live_result :
    [accepts true true false, accepts true false false, accepts true true true, accepts false false true] = [true, false, false, true] := by
  decide

theorem secret_segments_withhold_names :
    [[Segment.db, .pass], [.api, .key], [.basic, .auth], [.key], [.dbpassword], [.apikey], [.ssh, .auth, .sock, .key], [.git, .config, .key, .token]].map secretName = [true, true, true, true, true, true, true, true] ∧
      diff [named 0 [.db, .pass] (some 1) (some 2)] = [Change.mk 0 none none true] := by
  decide

theorem longer_segments_keep_names :
    [[Segment.git, .author, .name], [.ssh, .askpass], [.keyboard], [.ssh, .auth, .sock], [.git, .config, .key, .digit], []].map secretName = [false, false, false, false, false, false] ∧
      diff [named 0 [.git, .author, .name] (some 1) (some 2)] = [Change.mk 0 (some 1) (some 2) false] := by
  decide

theorem url_user_part_has_no_end_byte :
    insideChars.map (fun c => hasUserinfo (userUrl c)) = [true, true, true, true, true, true, true, true, true] ∧
      delimChars.map (fun c => hasUserinfo (userUrl c)) = [true, true, true] ∧
      [hasUserinfo secondUrl, hasUserinfo [.text, .atSign, .text], hasUserinfo [.text, .atSign, .text, .colon, .slash, .slash, .text], hasUserinfo []] = [true, false, false, false] ∧
      diff [urlVar 0 (userUrl .quote), urlVar 1 (userUrl .question), urlVar 2 [.text, .atSign, .text, .colon, .slash, .slash, .text]] = [Change.mk 0 none none true, Change.mk 1 none none true, Change.mk 2 (some 1) (some 2) false] := by
  decide

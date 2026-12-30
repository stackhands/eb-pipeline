/-
  Status durations for lenientDuration, lenientStepDuration, stepDuration, stepDurationText, targetDuration, statusTextDurations and statusJsonDurations in zig/summary.zig and cmdStatus in zig/eb_pipeline.zig.
-/
import ComparatorChallenges.StatusDurationsModel

theorem missing_duration_is_a_dash :
    [classify .absent, classify .nullValue] = [.dash, .dash] := by
  decide

theorem invalid_duration_is_named :
    [classify (.finite (-1)), classify .nonFinite, classify .wrongType, classify (.finite countedLimit)] = [.invalid, .invalid, .invalid, .invalid] := by
  decide

theorem known_duration_keeps_its_value :
    [classify (.finite 0), classify (.finite 125)] = [.seconds 0, .seconds 125] := by
  decide

theorem plain_status_has_no_step_lines :
    render false false (.finite 900) samplePhases samplePackages = [.run, .target (.seconds 900)] := by
  decide

theorem durations_list_every_step :
    render true false .absent samplePhases samplePackages = [.run, .target .dash, .step 0 (.seconds 125), .step 1 (.seconds 650), .step 2 .dash, .step 3 .invalid] := by
  decide

theorem lines_carry_package_durations :
    render true true (.finite 900) [] samplePackages = [.run, .target (.seconds 900), .package 7 (some (.seconds 32)), .package 8 (some .dash)] := by
  decide

theorem compare_refuses_durations :
    [accepts true true, accepts true false, accepts false true, accepts false false] = [false, true, true, true] := by
  decide

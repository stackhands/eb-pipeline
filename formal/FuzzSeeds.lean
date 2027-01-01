/-
  Data invariants for raw, pair, checkFile and checkDir in zig/fuzz_corpus.zig and gateRuns in build.zig.
-/
import ComparatorChallenges.FuzzSeedsModel

theorem moved_seed_keeps_bytes :
    raw (moveToSource ⟨.file, sample⟩) = sample := by
  decide

theorem moved_seed_is_in_source :
    (moveToSource ⟨.file, sample⟩).store = .source := by
  decide

theorem moved_seeds_keep_their_order :
    replayed [moveToSource ⟨.file, sample⟩, ⟨.file, [97]⟩, moveToSource ⟨.file, []⟩] = [sample, [97], []] ∧ paired (moveToSource ⟨.file, sample⟩) ⟨.file, [97]⟩ = [4, 105, 110, 0, 112, 1, 97] := by
  decide

theorem binary_name_refused :
    checkFile (.file .binary .text) = false ∧ checkFile (.file .binary .binary) = false := by
  decide

theorem binary_content_refused :
    checkFile (.file .plain .binary) = false := by
  decide

theorem other_entry_refused :
    checkFile .other = false := by
  decide

theorem plain_file_accepted :
    checkFile good = true ∧ checkDir [good, good] = true := by
  decide

theorem every_run_waits_for_corpus :
    runsStart 3 [good, .file .plain .binary] = [false, false, false] ∧ runsStart 3 [good] = [true, true, true] := by
  decide

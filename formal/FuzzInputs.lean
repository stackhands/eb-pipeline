import ComparatorChallenges.Model

/-
  Fuzz inputs and the fuzz build step.
  staysInside in zig/fuzz_scratch.zig keeps a fuzz open inside the scratch root.
  writeJsonString in zig/common.zig and fromHex32 in zig/attest.zig round trip.
  parseReport in zig/batch.zig keeps exit_code inside 32 bits.
  trimUnicode in zig/list.zig keeps an invalid UTF-8 tail and trims trailing Unicode whitespace.
  The fuzz build step uses safe optimization and a bounded limit.
  A rejected parseItem in zig/batch.zig releases argv and env_map.
  digestFromLog in zig/resume.zig releases the log text, the hash file and a formatted OS error.
  EnvMap.put in zig/resolve.zig releases the copies a duplicate key replaces and keeps the latest value.
  check in zig/cvmfs_archive.zig accepts a gzip of a tar it accepts and refuses a .tar.gz that is not gzip.
  splitArgs in zig/list.zig keeps a plain token as one word.
  Shell.parse in zig/completions.zig names bash, zsh and fish.
  parseLmodJson in zig/exec.zig reads an Lmod document whose status is true.
-/

theorem scratch_gate_stays_inside (nul absolute : Bool) (x y z : Part) :
    gate true ⟨nul, absolute, [x, y, z]⟩ = true → leaves ⟨nul, absolute, [x, y, z]⟩ = false := by
  cases nul <;> cases absolute <;> cases x <;> cases y <;> cases z <;> decide

theorem scratch_gate_refuses_link (x y z : Part) :
    hasLink [x, y, z] = true → gate true ⟨false, false, [x, y, z]⟩ = false := by
  cases x <;> cases y <;> cases z <;> decide

theorem json_string_round_trip (x y z : Byte) :
    readJson (writeJson [x, y, z]) = [x, y, z] := by
  cases x <;> cases y <;> cases z <;> decide

theorem hex_round_trip (x y : Nibble) :
    fromHex [hexChar x, hexChar y] = some [x, y] ∧ fromHex [.upper, hexChar y] = none := by
  cases x <;> cases y <;> decide

theorem report_exit_fits (c : Code) :
    (readExit c).isSome = true → fitsI32 c = true := by
  cases c <;> decide

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  decide

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  decide

theorem trim_keeps_invalid_tail (x y z : Octet) :
    keepsInvalid [x] = true ∧ keepsInvalid [x, y] = true ∧ keepsInvalid [x, y, z] = true := by
  cases x <;> cases y <;> cases z <;> decide

theorem trim_drops_trailing_whitespace (x y : Octet) (w : Space) :
    trimTail ([x, y] ++ spaceBytes w) = trimTail [x, y] := by
  cases x <;> cases y <;> cases w <;> decide

theorem rejected_item_releases_argv (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).argv = .released := by
  cases x <;> cases y <;> cases z <;> cases e <;> decide

theorem rejected_item_releases_env (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .rejected → (itemModel [x, y, z] e).env = .released := by
  cases x <;> cases y <;> cases z <;> cases e <;> decide

theorem accepted_item_hands_over (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .accepted →
      (argvOwned [x, y, z] = true → (itemModel [x, y, z] e).argv = .handed) ∧
      (envOwned e = true → (itemModel [x, y, z] e).env = .handed) := by
  cases x <;> cases y <;> cases z <;> cases e <;> decide

theorem digest_releases_log_text (l h : FileRead) (c : LogCount) :
    (digestModel l c h).logText = .released := by
  cases l <;> cases h <;> cases c <;> decide

theorem digest_releases_hash_file (l h : FileRead) (c : LogCount) :
    (digestModel l c h).hashFile = .released := by
  cases l <;> cases h <;> cases c <;> decide

theorem digest_releases_os_error (l h : FileRead) (c : LogCount) :
    (digestModel l c h).osError = .released := by
  cases l <;> cases h <;> cases c <;> decide

theorem digest_hands_result (l h : FileRead) (c : LogCount) :
    (digestModel l c h).result = .handed := by
  cases l <;> cases h <;> cases c <;> decide

theorem duplicate_env_releases_spare_key (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).spareKey = .released := by
  cases k1 <;> cases k2 <;> cases v1 <;> cases v2 <;> decide

theorem duplicate_env_releases_replaced_value (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).replacedVal = .released := by
  cases k1 <;> cases k2 <;> cases v1 <;> cases v2 <;> decide

theorem duplicate_env_keeps_latest (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).latest = v2 := by
  cases k1 <;> cases k2 <;> cases v1 <;> cases v2 <;> decide

theorem gzip_round_trip_agrees (t : Tar) :
    archiveCheck .tarGz (.gzip t) = archiveCheck .tar (.plain t) := by
  cases t <;> decide

theorem gunzip_refuses_non_gzip :
    archiveCheck .tarGz .notGzip = false := by
  decide

theorem gunzip_refuses_trailing_bytes (t : Tar) :
    archiveCheck .tarGz (.gzipTrailing t) = false := by
  cases t <;> decide

theorem split_args_keeps_plain_token (x y z : ArgByte) :
    plainToken [x, y, z] = true → splitArgsModel [x, y, z] = [[x, y, z]] := by
  cases x <;> cases y <;> cases z <;> decide

theorem shell_parse_names_shells (s : ShellName) :
    shellParse s = (if s == .other then none else some s) := by
  cases s <;> decide

theorem lmod_reads_status_document (d : LmodDoc) :
    lmodParse d = (d == .status) := by
  cases d <;> decide

theorem manifest_absolute_directory_refused (x y z : Part) :
    gate true ⟨false, true, [x, y, z]⟩ = false := by
  cases x <;> cases y <;> cases z <;> decide

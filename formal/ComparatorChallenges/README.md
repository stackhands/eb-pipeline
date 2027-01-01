# Comparator challenges

`formal/ComparatorChallenges/Model.lean` is the shared vocabulary.
The first eight challenge modules in the table below import this vocabulary and state theorems about it.
`formal/FuzzInputs.lean` and `formal/RunLocked.lean` import the same vocabulary and prove those statements.
Every other challenge module imports its own definitions, as `LockOpen.lean` imports `LockOpenModel.lean`.
Each challenge module states its theorems with their proofs.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems and that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `Scratch.lean` | `scratch_gate_stays_inside`, `scratch_gate_refuses_link`, `manifest_absolute_directory_refused` |
| `Codecs.lean` | `json_string_round_trip`, `hex_round_trip`, `report_exit_fits` |
| `FuzzStep.lean` | `fuzz_step_is_safe`, `fuzz_step_is_bounded`, `corpus_then_empty_replayed` |
| `Trim.lean` | `trim_keeps_invalid_tail`, `trim_drops_trailing_whitespace` |
| `Leaks.lean` | `rejected_item_releases_argv`, `rejected_item_releases_env`, `accepted_item_hands_over`, `digest_releases_log_text`, `digest_releases_hash_file`, `digest_releases_os_error`, `digest_hands_result`, `duplicate_env_releases_spare_key`, `duplicate_env_releases_replaced_value`, `duplicate_env_keeps_latest` |
| `Archive.lean` | `gzip_round_trip_agrees`, `gunzip_refuses_non_gzip`, `gunzip_refuses_trailing_bytes` |
| `Words.lean` | `split_args_keeps_plain_token`, `shell_parse_names_shells`, `lmod_reads_status_document` |
| `RunLocked.lean` | `locked_accepts_only_matching`, `locked_refuses_difference`, `locked_refuses_input_change`, `unlocked_always_proceeds`, `absent_run_id_adopts_saved`, `given_run_id_stays`, `absent_stamp_adopts_saved`, `given_stamp_stays`, `unlocked_absent_identity_uses_clock`, `saved_record_must_agree`, `either_worker_rendering_matches` |
| `ElfCheck.lean` | `plain_file_is_ignored`, `malformed_elf_is_refused`, `foreign_interpreter_is_refused`, `eessi_interpreter_is_accepted`, `foreign_library_is_refused`, `origin_library_is_accepted`, `sibling_prefix_is_refused`, `hyphen_becomes_min`, `plus_becomes_plus`, `dot_is_dropped`, `software_flag_is_kept` |
| `ElfMap.lean` | `inspected_files_leave_no_mapping`, `second_interpreter_is_refused`, `second_dynamic_is_refused`, `one_of_each_header_is_accepted` |
| `StatusDurations.lean` | `missing_duration_is_a_dash`, `invalid_duration_is_named`, `known_duration_keeps_its_value`, `plain_status_has_no_step_lines`, `durations_list_every_step`, `lines_carry_package_durations`, `compare_refuses_durations` |
| `CheckOrder.lean` | `sigint_wins`, `term_when_no_interrupt`, `usage_before_failure`, `failure_before_refusal`, `refusal_before_other`, `examples` |
| `ResultDuration.lean` | `duration_refuses_nonfinite`, `duration_refuses_negative`, `duration_refuses_at_limit`, `duration_refuses_counted_limit`, `durationFits_exact`, `duration_accepts_zero_and_below_limit` |
| `RunDefaultPull.lean` | `static_units_stay`, `unsharded_units_stay`, `a_schedule_is_pulled_by_default`, `the_default_never_refuses`, `the_default_pulls_only_a_plan_it_can` |
| `StampType.lean` | `listed_directory_stays`, `listed_file_leaves`, `listed_link_leaves`, `unknown_uses_stat`, `unknown_stat_failure` |
| `EnvDiff.lean` | `diff_lists_exactly_the_changed_names`, `unchanged_names_are_absent`, `plain_changes_keep_both_values`, `secret_values_are_withheld`, `plain_result_has_no_env_diff`, `env_diff_needs_a_live_result`, `secret_segments_withhold_names`, `longer_segments_keep_names`, `url_user_part_has_no_end_byte` |
| `StatusLines.lean` | `success_is_not_a_line`, `other_statuses_are_lines`, `lines_keep_package_order`, `plain_text_has_no_package_lines`, `unreadable_summary_has_no_package_lines`, `json_stays_one_document`, `json_lines_are_the_unfinished_packages`, `json_without_lines_keeps_every_package`, `unreadable_run_is_a_problem`, `selection_ignores_lines`, `target_lines_stay_on_that_target` |
| `StatusLineCount.lean` | `lines_match_unfinished`, `flag_off_lists_zero`, `unreadable_lists_zero`, `success_adds_zero`, `other_adds_one`, `partition_three`, `text_matches_json`, `unfinished_at_most_length`, `counts_partition_all` |
| `FuzzSeeds.lean` | `moved_seed_keeps_bytes`, `moved_seed_is_in_source`, `moved_seeds_keep_their_order`, `binary_name_refused`, `binary_content_refused`, `other_entry_refused`, `plain_file_accepted`, `every_run_waits_for_corpus` |
| `StatusCompare.lean` | `a_run_compared_with_itself_reports_no_differing_package`, `a_changed_status_is_a_differing_package`, `a_package_only_one_run_has_differs`, `a_list_compared_with_itself_reports_no_differing_package`, `newest_run_is_the_greatest_stamp`, `empty_log_root_has_no_newest`, `flags_keep_the_newest_and_the_named_run`, `target_does_not_replace_the_newest_stamp`, `a_compared_run_with_no_directory_is_refused`, `a_compared_summary_with_no_entry_is_refused`, `a_missing_summary_names_the_run_that_lacks_it` |
| `WorkerLines.lean` | `reminder_minutes_follow_the_monotonic_clock`, `parse_keeps_the_worker_and_drops_the_anchor`, `wraps_is_the_live_slurm_handshake`, `started_line_suppresses_a_due_reminder`, `queued_line_without_a_job_is_ignored`, `queued_slice_starts_before_it_ends`, `queued_slice_still_needs_a_job_id`, `bare_queued_line_is_ignored`, `queued_id_follows_job_id` |
| `DroppedEnv.lean` | `dropped_secret_is_withheld`, `dropped_plain_value_is_printed`, `dropped_copy_of_a_secret_is_withheld`, `warning_agrees_with_env_diff`, `github_prefixes_mark_a_value`, `mysql_pwd_is_a_secret_name`, `pwd_and_oldpwd_stay_plain` |
| `LockOpen.lean` | `fifo_lock_returns`, `fifo_lock_is_refused`, `idle_fifo_is_refused`, `opened_fifo_is_refused`, `opened_fifo_does_not_wait`, `other_lock_is_refused`, `regular_lock_is_taken`, `absent_lock_is_taken`, `symlink_is_not_followed`, `directory_lock_is_dir`, `socket_lock_is_refused`, `socket_refused_without_type_check`, `device_lock_is_refused`, `path_open_is_not_a_lock`, `absent_without_creat_is_not_taken`, `open_lock_forces_nonblock`, `open_lock_forces_nofollow`, `open_lock_forces_cloexec`, `lock_open_numbers`, `classify_leaves_fifo_peer` |
| `SiteApproval.lean` | `only_approved_bytes_run`, `approved_bytes_run`, `unlisted_bytes_are_refused`, `malformed_list_is_a_usage_error`, `run_uses_the_checked_bytes`, `later_edits_do_not_change_the_outcome`, `without_the_flag_nothing_is_checked` |
| `WorkerStatus.lean` | `launch_line_only_for_live_slurm`, `reminder_repeats_a_queued_allocation`, `reminder_waits_fifteen_minutes`, `started_worker_ends_reminders`, `unqueued_allocation_has_no_reminder`, `queued_allocation_is_reported`, `started_worker_is_reported`, `local_run_keeps_its_console`, `reminder_interval_is_fifteen_minutes`, `first_reminder_reports_fifteen_minutes`, `reminder_is_quiet_before_fifteen_minutes`, `second_reminder_reports_thirty_minutes`, `scan_before_reminder`, `queued_reminder_survives_a_scan_without_a_start` |
| `RunPull.lean` | `pull_without_shard_plan_is_refused`, `cpu_prerequisites_are_refused`, `one_kind_of_node_is_pulled`, `without_pull_units_stay`, `reported_line_is_finalized`, `unreported_line_of_a_clean_agent_is_elsewhere`, `unreported_line_of_a_failed_agent_names_the_agent`, `given_cores_are_kept`, `slurm_cores_fill_absent_cores`, `slurm_memory_fills_absent_memory`, `given_memory_is_kept`, `absent_cores_are_at_least_one`, `absent_cores_fit_u32`, `given_zero_memory_is_kept`, `rewritten_run_id_is_refused`, `pulled_footprint_is_the_sum`, `full_affinity_mask_is_counted` |
| `SummaryRange.lean` | `fitI32_accepts_bounds`, `fitI32_refuses_outside`, `fitI32_refuses_wider_than_i64`, `fitI32_exact`, `duration_refuses_nonfinite`, `duration_refuses_negative`, `duration_refuses_at_limit`, `duration_refuses_counted_limit`, `durationFits_exact`, `duration_accepts_zero_and_below_limit` |
| `LeanInstall.lean` | `pending_install_holds_proofs`, `running_install_holds_proofs`, `failed_install_holds_proofs`, `finished_install_releases_proofs` |
| `ModuleExecLocate.lean` | `setup_file_wins`, `site_lmod_before_discovery`, `discovery_before_known_setup`, `known_setup_when_discovery_fails`, `nothing_found_is_refused`, `named_setup_with_a_command`, `named_setup_without_a_command_refuses`, `site_lmod_before_later_sources`, `discovered_lmod_before_environment_modules`, `environment_modules_before_known_setup`, `known_setup_when_nothing_earlier_is_found`, `no_module_command_is_refused`, `comment_only_setup_ignores_ambient_commands`, `sourced_command_before_ambient_commands`, `sourced_command_before_assigned_commands`, `assigned_lmod_is_the_setup_command`, `assigned_modules_is_the_setup_command`, `beside_lmod_is_the_setup_command`, `modulecmd_in_file_is_the_setup_command`, `no_phase_starts_a_shell`, `shell_flag_starts_no_phase` |
| `ModuleExecRun.lean` | `use_follows_purge`, `load_follows_use`, `exec_follows_load`, `found_module_command_purges`, `missing_module_command_stops`, `exec_after_modules`, `no_exec_after_failed_load`, `no_exec_without_a_module_command`, `lmod_is_applied_through_lmod_python`, `environment_modules_is_applied_through_modulecmd_python`, `lmod_uses_lmod_python`, `modules_use_modulecmd_python`, `neither_kind_starts_a_shell`, `requested_shell_is_ignored`, `eessi_lmod_and_modulepath_share_a_repository`, `eessi_lmod_from_EESSI_CVMFS_REPO`, `eessi_lmod_from_the_public_repository`, `commented_modulecmd_names_no_command`, `later_modulecmd_after_a_missing_one`, `sourced_leftover_keeps_assigned_lmod`, `sourced_leftover_keeps_assigned_modules` |
| `ResumePreviewSetup.lean` | `dry_with_resume_is_preview`, `dry_without_resume_is_fresh`, `preview_evaluates_prior`, `preview_starts_no_build`, `skipped_unit_is_skip`, `rebuilt_unit_is_rebuild`, `preview_log_stamp_is_separate`, `live_log_stamp_stays`, `scope_log_dir_preview`, `scope_log_dir_live`, `shard_dir_preview`, `shard_dir_live`, `preview_shard_dir_avoids_suffixed_run_id`, `preview_starts_no_oom`, `preview_requires_no_job_id`, `exit_codes` |
| `ResumePreviewOutcome.lean` | `preview_never_fetches`, `preview_never_builds`, `preview_writes_no_run_summary`, `preview_writes_no_result_metrics_or_summary`, `preview_disabled_exits_2`, `preview_mismatch_exits_78`, `preview_match_prints_skip`, `preview_match_prints_rebuild`, `preview_checks_versions`, `preview_skips_attest_and_rotate`, `fresh_dry_starts_nothing`, `live_mismatch_exits_78`, `live_match_fetches_and_builds`, `live_records_run_summary`, `plain_live_records_run_summary`, `two_units_partition` |
| `IntegrationSmokeSetup.lean` | `load_follows_download`, `done_follows_cvmfs`, `download_does_not_follow_done`, `steps_increase`, `install_needs_a_matching_checksum`, `unchecked_release_is_not_installed`, `mismatched_release_is_not_installed`, `download_follows_the_apptainer_check`, `exec_follows_the_host_download`, `reuse_follows_exec`, `load_follows_reuse`, `exec_does_not_follow_load`, `ready_tools_are_reused`, `reuse_outside_the_image_is_refused`, `reuse_without_the_ready_flag_is_refused`, `reuse_without_the_tools_is_refused` |
| `IntegrationSmokeChecks.lean` | `plain_name_matches`, `starred_name_matches`, `other_name_misses`, `shard_zero_is_accepted`, `shard_three_is_accepted`, `shard_one_is_refused`, `shard_two_is_refused`, `stub_list_is_recorded`, `stub_unknown_is_refused`, `stub_trace_publishes`, `machine_returns_accepted_architecture`, `failed_uname_is_refused`, `relative_work_is_resolved`, `absolute_work_stays` |
| `ChallengeDiscovery.lean` | `every_json_found`, `other_entries_skipped`, `found_in_name_order`, `empty_set_refused`, `unnamed_challenge_refused`, `checked_equals_found`, `build_before_check` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.
`formal/comparator_check.zig` discovers its challenges from the JSON files in `formal/ComparatorChallenges/`.
It takes every `*.json` file directly in `formal/ComparatorChallenges/`, in the byte order of the file names, and skips names that start with a dot.
It fails when that directory is missing or has no such file.
The check also fails when no JSON file names one of the challenge modules as its `challenge_module`.
Every `*.lean` file directly in that directory is a challenge module, except vocabulary files, whose names end in `Model.lean`.
A new challenge therefore needs no edit to `formal/comparator_check.zig`.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check in the same step as the existing Lean 4 and Temporal Logic of Actions checks.
In both modes, the check builds the challenge module and the solution module of each challenge with `lake build` before it checks that challenge.

Install `comparator`, `landrun` and `lean4export` on `PATH` to use Comparator.
Lean 4.34.1 is the pinned toolchain, so use the standalone Comparator.
`COMPARATOR` names another Comparator binary.

The same check by hand, from `formal/`:

```sh
lake build
lake env comparator ComparatorChallenges/Scratch.json
```

## Fallback

`formal/comparator_check.zig` uses its fallback when `comparator` is absent from `PATH`.
The fallback exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export holds the theorem's type, the declarations that type uses, and the axioms its proof uses.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` requires `comparator` on `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.

## Shared checker

`formal/comparator_check.zig` is an unchanged copy of the canonical `formal/comparator_check.zig` in [zig-common](https://github.com/stackhands/zig-common/blob/develop/formal/comparator_check.zig).
`formal/comparator_check.sha256` records the SHA-256 of that file and the zig-common commit it was copied from.
Change the checker in zig-common first, then copy it here and update `formal/comparator_check.sha256`.

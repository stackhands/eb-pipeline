/-
  Data invariants for parse, listed and check in zig/site_approval.zig, loadText in zig/site.zig and approveSite, loadSiteText, runGates and cmdRun in zig/eb_pipeline.zig.
-/
import ComparatorChallenges.SiteApprovalModel

theorem only_approved_bytes_run (l : Listing) (b a : Body) :
    started (cmdRun true l b a) = true → approves l b = true := by
  decide +revert

theorem approved_bytes_run (l : Listing) (b a : Body) :
    approves l b = true → started (cmdRun true l b a) = true := by
  decide +revert

theorem unlisted_bytes_are_refused (l : Listing) (b a : Body) :
    isMalformed l = false → approves l b = false → cmdRun true l b a = .refused := by
  decide +revert

theorem malformed_list_is_a_usage_error (l : Listing) (b a : Body) :
    isMalformed l = true → cmdRun true l b a = .usage := by
  decide +revert

theorem run_uses_the_checked_bytes (l : Listing) (b a : Body) :
    (used (cmdRun true l b a)).all (fun u => u == b) = true := by
  decide +revert

theorem later_edits_do_not_change_the_outcome (l : Listing) (b a c : Body) :
    cmdRun true l b a = cmdRun true l b c := by
  decide +revert

theorem without_the_flag_nothing_is_checked (l : Listing) (b a : Body) :
    started (cmdRun false l b a) = true := by
  decide +revert

/-
  Data invariants for decide, identity, attestAgrees and sameRendering in
  zig/locked.zig.
-/
import ComparatorChallenges.Model

theorem locked_accepts_only_matching (samePlan attestOk : Bool) :
    lockDecide true samePlan attestOk = LockVerdict.proceed ↔ samePlan = true ∧ attestOk = true := by
  decide +revert

theorem locked_refuses_difference (attestOk : Bool) :
    lockDecide true false attestOk = LockVerdict.refuse := by
  decide +revert

theorem locked_refuses_input_change (samePlan : Bool) :
    lockDecide true samePlan false = LockVerdict.refuse := by
  decide +revert

theorem unlocked_always_proceeds (samePlan attestOk : Bool) :
    lockDecide false samePlan attestOk = LockVerdict.proceed := by
  decide +revert

theorem absent_run_id_adopts_saved :
    lockRunId true false = LockId.saved := by
  decide +revert

theorem given_run_id_stays (locked : Bool) :
    lockRunId locked true = LockId.given := by
  decide +revert

theorem absent_stamp_adopts_saved :
    lockStamp true false = LockId.saved := by
  decide +revert

theorem given_stamp_stays (locked : Bool) :
    lockStamp locked true = LockId.given := by
  decide +revert

theorem unlocked_absent_identity_uses_clock :
    lockRunId false false = LockId.clock ∧ lockStamp false false = LockId.clock := by
  decide +revert

theorem saved_record_must_agree (currentPresent equal : Bool) :
    lockAttest true currentPresent equal = (currentPresent && equal) := by
  decide +revert

theorem either_worker_rendering_matches (live dry : Bool) :
    lockRendering live dry = true ↔ live = true ∨ dry = true := by
  decide +revert

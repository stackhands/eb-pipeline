import ComparatorChallenges.Model

theorem locked_accepts_only_matching (samePlan attestOk : Bool) :
    lockDecide true samePlan attestOk = LockVerdict.proceed ↔ samePlan = true ∧ attestOk = true := by
  cases attestOk <;> cases samePlan <;> decide

theorem locked_refuses_difference (attestOk : Bool) :
    lockDecide true false attestOk = LockVerdict.refuse := by
  cases attestOk <;> decide

theorem locked_refuses_input_change (samePlan : Bool) :
    lockDecide true samePlan false = LockVerdict.refuse := by
  cases samePlan <;> decide

theorem unlocked_always_proceeds (samePlan attestOk : Bool) :
    lockDecide false samePlan attestOk = LockVerdict.proceed := by
  cases attestOk <;> cases samePlan <;> decide

theorem absent_run_id_adopts_saved :
    lockRunId true false = LockId.saved := by
  decide

theorem given_run_id_stays (locked : Bool) :
    lockRunId locked true = LockId.given := by
  cases locked <;> decide

theorem absent_stamp_adopts_saved :
    lockStamp true false = LockId.saved := by
  decide

theorem given_stamp_stays (locked : Bool) :
    lockStamp locked true = LockId.given := by
  cases locked <;> decide

theorem unlocked_absent_identity_uses_clock :
    lockRunId false false = LockId.clock ∧ lockStamp false false = LockId.clock := by
  decide

theorem saved_record_must_agree (currentPresent equal : Bool) :
    lockAttest true currentPresent equal = (currentPresent && equal) := by
  cases equal <;> cases currentPresent <;> decide

theorem either_worker_rendering_matches (live dry : Bool) :
    lockRendering live dry = true ↔ live = true ∨ dry = true := by
  cases dry <;> cases live <;> decide

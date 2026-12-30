inductive LockVerdict where
  | proceed
  | refuse
  deriving DecidableEq, Repr

def lockDecide (locked samePlan attestOk : Bool) : LockVerdict :=
  if !locked then LockVerdict.proceed
  else if samePlan && attestOk then LockVerdict.proceed
  else LockVerdict.refuse

inductive LockId where
  | given
  | saved
  | clock
  deriving DecidableEq, Repr

def lockRunId (locked hasGiven : Bool) : LockId :=
  if hasGiven && !locked then LockId.given
  else if locked then LockId.saved
  else LockId.clock

def lockStamp (locked hasGiven : Bool) : LockId :=
  if hasGiven then LockId.given
  else if locked then LockId.saved
  else LockId.clock

def lockAttest (savedPresent currentPresent equal : Bool) : Bool :=
  if !savedPresent then true
  else currentPresent && equal

def lockRendering (live dry : Bool) : Bool :=
  live || dry

theorem given_run_id_stays (locked : Bool) :
    lockRunId locked true = LockId.given := by
  decide +revert

inductive LockVerdict where
  | proceed
  | refuse
  deriving DecidableEq, Repr

def lockDecide (locked samePlan attestOk : Bool) : LockVerdict :=
  if !locked then LockVerdict.proceed
  else if samePlan then LockVerdict.proceed
  else LockVerdict.refuse

inductive LockId where
  | given
  | saved
  | clock
  deriving DecidableEq, Repr

def lockRunId (locked hasGiven : Bool) : LockId :=
  if hasGiven then LockId.given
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

theorem locked_refuses_input_change (samePlan : Bool) :
    lockDecide true samePlan false = LockVerdict.refuse := by
  decide +revert

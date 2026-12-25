def waitingLen : Nat := 10
def reasonLen : Nat := 33

inductive QueuedSlice where
  | none
  | job
  | panic
  deriving DecidableEq

def queuedSlice (lineLen : Nat) (starts ends : Bool) : QueuedSlice :=
  if starts && ends then
    if lineLen > waitingLen + reasonLen then QueuedSlice.job else QueuedSlice.none
  else QueuedSlice.none

inductive Parsed where
  | queued
  | started
  deriving DecidableEq

def acceptQueued (slice : QueuedSlice) (_id : List Nat) : Option Parsed :=
  match slice with
  | QueuedSlice.job => some Parsed.queued
  | QueuedSlice.none => none
  | QueuedSlice.panic => none

theorem queued_slice_still_needs_a_job_id :
    acceptQueued (queuedSlice 44 true true) [1] = some Parsed.queued
    ∧ acceptQueued (queuedSlice 44 true true) [0] = none
    ∧ acceptQueued (queuedSlice 42 true true) [1] = none
    ∧ acceptQueued (queuedSlice 43 true true) [] = none
    ∧ acceptQueued (queuedSlice 45 true true) [1, 0] = some Parsed.queued
    ∧ acceptQueued (queuedSlice 45 true true) [0, 1] = none := by
  decide

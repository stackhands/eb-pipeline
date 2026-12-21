def waitingLen : Nat := 10
def reasonLen : Nat := 33

inductive QueuedSlice where
  | none
  | job
  | panic
  deriving DecidableEq

def queuedSlice (lineLen : Nat) (starts ends : Bool) : QueuedSlice :=
  if starts && ends then
    if lineLen ≥ waitingLen + reasonLen then QueuedSlice.job else QueuedSlice.panic
  else QueuedSlice.none

theorem queued_line_without_a_job_is_ignored :
    waitingLen = 10
    ∧ reasonLen = 33
    ∧ queuedSlice 42 true true = QueuedSlice.none
    ∧ queuedSlice 43 true true = QueuedSlice.none
    ∧ queuedSlice 44 true true = QueuedSlice.job
    ∧ queuedSlice 44 false true = QueuedSlice.none
    ∧ queuedSlice 44 true false = QueuedSlice.none := by
  decide

/-
  Data invariants for jobId, stepId, parse, wraps and Watch.reminderDue
  in zig/worker_status.zig, and for the reminder decision in Watch.poll.
  queuedSlice covers the queued branch of parse.
  A Zig slice panics when its start index is past its end index.
-/

def nsPerMin : Nat := 60 * 1000000000

def remindEvery : Nat := 15 * nsPerMin

def minutesDue (queued started : Bool) (now queuedAt next : Nat) : Option Nat :=
  if !queued || started || now < next then none else some ((now - queuedAt) / nsPerMin)

theorem reminder_minutes_follow_the_monotonic_clock :
    remindEvery = 15 * 60 * 1000000000
    ∧ minutesDue true false (1 + remindEvery) 1 (1 + remindEvery) = some 15
    ∧ minutesDue true false (1 + 2 * remindEvery) 1 (1 + 2 * remindEvery) = some 30
    ∧ minutesDue true false remindEvery 1 (1 + remindEvery) = none
    ∧ minutesDue true true (1 + 9 * remindEvery) 1 (1 + remindEvery) = none
    ∧ minutesDue false false (1 + remindEvery) 1 (1 + remindEvery) = none := by
  decide

def jobId (digits : List Nat) : Bool :=
  match digits with
  | [] => false
  | head :: _ =>
    decide (head ≠ 0) && decide (digits.length ≤ 20) && digits.all (fun d => decide (d < 10))

def stepDigits (digits : List Nat) : Bool :=
  decide (digits = [0]) || jobId digits

inductive Step where
  | digits (d : List Nat)
  | batch
  | extern
  | interactive
  | dash
  deriving DecidableEq

def stepOk : Step → Bool
  | Step.digits d => stepDigits d
  | Step.batch => true
  | Step.extern => true
  | Step.interactive => true
  | Step.dash => true

inductive Line where
  | queued (id : List Nat)
  | started (id : List Nat) (step : Step)
  | anchor
  | extra
  deriving DecidableEq

inductive Parsed where
  | queued
  | started
  deriving DecidableEq

def parse : Line → Option Parsed
  | Line.queued id => if jobId id then some Parsed.queued else none
  | Line.started id step => if jobId id && stepOk step then some Parsed.started else none
  | Line.anchor => none
  | Line.extra => none

theorem parse_keeps_the_worker_and_drops_the_anchor :
    jobId [1, 0, 4] = true
    ∧ jobId [0, 1, 0, 4] = false
    ∧ jobId [] = false
    ∧ jobId (List.replicate 20 1) = true
    ∧ jobId (List.replicate 21 1) = false
    ∧ stepOk (Step.digits [0]) = true
    ∧ stepOk Step.batch = true
    ∧ stepOk Step.extern = true
    ∧ stepOk Step.interactive = true
    ∧ stepOk Step.dash = true
    ∧ stepOk (Step.digits [0, 1]) = false
    ∧ parse (Line.queued [1, 0, 4]) = some Parsed.queued
    ∧ parse (Line.started [1, 0, 4] (Step.digits [0])) = some Parsed.started
    ∧ parse (Line.queued [0, 1, 0, 4]) = none
    ∧ parse Line.anchor = none
    ∧ parse Line.extra = none := by
  decide

inductive Arg where
  | status
  | dash
  | other
  deriving DecidableEq

def wraps : List Arg → Bool
  | [] => false
  | _ :: [] => false
  | Arg.status :: Arg.dash :: _ => true
  | _ :: rest => wraps rest

theorem wraps_is_the_live_slurm_handshake :
    wraps [Arg.other, Arg.status, Arg.dash, Arg.other] = true
    ∧ wraps [Arg.other, Arg.other] = false
    ∧ wraps [Arg.other, Arg.status] = false
    ∧ wraps [] = false := by
  decide

inductive LogLine where
  | quiet
  | started
  deriving DecidableEq

def remindAfterScan (due queued started : Bool) (line : LogLine) : Bool :=
  let startedNow := started || line == LogLine.started
  due && queued && !startedNow

theorem started_line_suppresses_a_due_reminder :
    remindAfterScan true true false LogLine.started = false
    ∧ remindAfterScan true true false LogLine.quiet = true := by
  decide

def waitingLen : Nat := 10
def reasonLen : Nat := 33

def sliceEnd (lineLen : Nat) : Nat := lineLen - reasonLen

inductive QueuedSlice where
  | none
  | job
  | panic
  deriving DecidableEq

def queuedSlice (lineLen : Nat) (starts ends : Bool) : QueuedSlice :=
  if starts && ends then
    if lineLen > waitingLen + reasonLen then QueuedSlice.job else QueuedSlice.none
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

def guardMatchesSlice (lineLen : Nat) : Bool :=
  (lineLen > waitingLen + reasonLen) == (waitingLen < sliceEnd lineLen)

theorem queued_slice_starts_before_it_ends :
    waitingLen + reasonLen - 1 = 42
    ∧ sliceEnd (waitingLen + reasonLen - 1) = 9
    ∧ waitingLen > sliceEnd (waitingLen + reasonLen - 1)
    ∧ sliceEnd (waitingLen + reasonLen) = waitingLen
    ∧ sliceEnd (waitingLen + reasonLen + 1) = 11
    ∧ waitingLen < sliceEnd (waitingLen + reasonLen + 1)
    ∧ (List.range 80).all guardMatchesSlice = true := by
  decide

def acceptQueued (slice : QueuedSlice) (id : List Nat) : Option Parsed :=
  match slice with
  | QueuedSlice.job => if jobId id then some Parsed.queued else none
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

def waitingBytes : List Nat :=
  [115, 114, 117, 110, 58, 32, 106, 111, 98, 32]

def reasonBytes : List Nat :=
  [32, 113, 117, 101, 117, 101, 100, 32, 97, 110, 100, 32, 119, 97, 105, 116, 105, 110, 103, 32, 102, 111, 114, 32, 114, 101, 115, 111, 117, 114, 99, 101, 115]

def byteAt (xs : List Nat) (i : Nat) : Nat :=
  (xs.drop i).headD 0

def overlapDisagrees (lineLen : Nat) : Bool :=
  let start := lineLen - reasonLen
  let mismatch (i : Nat) : Bool :=
    i ≥ start && i < waitingLen && byteAt waitingBytes i ≠ byteAt reasonBytes (i - start)
  if lineLen < reasonLen then true
  else
    mismatch 0 || mismatch 1 || mismatch 2 || mismatch 3 || mismatch 4 ||
      mismatch 5 || mismatch 6 || mismatch 7 || mismatch 8 || mismatch 9

def digitValue (b : Nat) : Option Nat :=
  if b ≥ 48 && b < 58 then some (b - 48) else none

def byteDigits : List Nat → Option (List Nat)
  | [] => some []
  | b :: rest =>
    match digitValue b, byteDigits rest with
    | some d, some ds => some (d :: ds)
    | _, _ => none

def hasWaiting (line : List Nat) : Bool :=
  line.take waitingLen == waitingBytes

def hasReason (line : List Nat) : Bool :=
  line.length ≥ reasonLen && line.drop (line.length - reasonLen) == reasonBytes

def middleBytes (line : List Nat) : List Nat :=
  (line.drop waitingLen).take (line.length - waitingLen - reasonLen)

def parseQueued (line : List Nat) : QueuedSlice :=
  if hasWaiting line && hasReason line then
    if line.length > waitingLen + reasonLen then
      match byteDigits (middleBytes line) with
      | some ds => if jobId ds then QueuedSlice.job else QueuedSlice.none
      | none => QueuedSlice.none
    else QueuedSlice.none
  else QueuedSlice.none

def digitByte (d : Nat) : Nat :=
  48 + d

def queuedBytes (digits : List Nat) : List Nat :=
  waitingBytes ++ digits.map digitByte ++ reasonBytes

def bareQueuedBytes : List Nat :=
  waitingBytes.take (waitingLen - 1) ++ reasonBytes

def emptyQueuedBytes : List Nat :=
  waitingBytes ++ reasonBytes

theorem bare_queued_line_is_ignored :
    waitingBytes = [115, 114, 117, 110, 58, 32, 106, 111, 98, 32]
    ∧ reasonBytes = [32, 113, 117, 101, 117, 101, 100, 32, 97, 110, 100, 32, 119, 97, 105, 116, 105, 110, 103, 32, 102, 111, 114, 32, 114, 101, 115, 111, 117, 114, 99, 101, 115]
    ∧ waitingBytes.length = waitingLen
    ∧ reasonBytes.length = reasonLen
    ∧ bareQueuedBytes.length = 42
    ∧ hasWaiting bareQueuedBytes = true
    ∧ hasReason bareQueuedBytes = true
    ∧ bareQueuedBytes.length - reasonLen = 9
    ∧ waitingLen > bareQueuedBytes.length - reasonLen
    ∧ parseQueued bareQueuedBytes = QueuedSlice.none
    ∧ emptyQueuedBytes.length = 43
    ∧ hasWaiting emptyQueuedBytes = true
    ∧ hasReason emptyQueuedBytes = true
    ∧ parseQueued emptyQueuedBytes = QueuedSlice.none
    ∧ overlapDisagrees 33 = true
    ∧ overlapDisagrees 34 = true
    ∧ overlapDisagrees 35 = true
    ∧ overlapDisagrees 36 = true
    ∧ overlapDisagrees 37 = true
    ∧ overlapDisagrees 38 = true
    ∧ overlapDisagrees 39 = true
    ∧ overlapDisagrees 40 = true
    ∧ overlapDisagrees 41 = true
    ∧ overlapDisagrees 42 = false
    ∧ overlapDisagrees 43 = false := by
  decide

theorem queued_id_follows_job_id :
    parseQueued (queuedBytes [1]) = QueuedSlice.job
    ∧ (queuedBytes [1]).length = 44
    ∧ parseQueued (queuedBytes [0]) = QueuedSlice.none
    ∧ (queuedBytes [0]).length = 44
    ∧ parseQueued (queuedBytes [1, 0, 4]) = QueuedSlice.job
    ∧ queuedBytes [1, 0, 4] = waitingBytes ++ [49, 48, 52] ++ reasonBytes
    ∧ (queuedBytes [1, 0, 4]).length = 46
    ∧ parseQueued (queuedBytes [0, 1, 0, 4]) = QueuedSlice.none
    ∧ (queuedBytes [0, 1, 0, 4]).length = 47
    ∧ parseQueued (queuedBytes (List.replicate 20 1)) = QueuedSlice.job
    ∧ (queuedBytes (List.replicate 20 1)).length = 63
    ∧ parseQueued (queuedBytes (List.replicate 21 1)) = QueuedSlice.none
    ∧ (queuedBytes (List.replicate 21 1)).length = 64
    ∧ parseQueued (waitingBytes ++ [97] ++ reasonBytes) = QueuedSlice.none
    ∧ (waitingBytes ++ [97] ++ reasonBytes).length = 44
    ∧ parseQueued emptyQueuedBytes = QueuedSlice.none := by
  decide

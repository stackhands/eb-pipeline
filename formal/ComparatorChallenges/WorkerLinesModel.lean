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

inductive LogLine where
  | quiet
  | started
  deriving DecidableEq

def remindAfterScan (due queued started : Bool) (line : LogLine) : Bool :=
  let startedNow := started || line == LogLine.started
  due && queued && !startedNow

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

def guardMatchesSlice (lineLen : Nat) : Bool :=
  (lineLen > waitingLen + reasonLen) == (waitingLen < sliceEnd lineLen)

def acceptQueued (slice : QueuedSlice) (id : List Nat) : Option Parsed :=
  match slice with
  | QueuedSlice.job => if jobId id then some Parsed.queued else none
  | QueuedSlice.none => none
  | QueuedSlice.panic => none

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

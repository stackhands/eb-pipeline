def waitingLen : Nat := 10
def reasonLen : Nat := 33

inductive QueuedSlice where
  | none
  | job
  | panic
  deriving DecidableEq

def jobId (digits : List Nat) : Bool :=
  match digits with
  | [] => false
  | head :: _ =>
    decide (head ≠ 0) && decide (digits.length ≤ 20) && digits.all (fun d => decide (d < 10))

-- waitingBytes and reasonBytes are the bytes of waiting and reason in zig/worker_status.zig.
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
    if waitingLen > line.length - reasonLen then QueuedSlice.panic
    else
      match byteDigits (middleBytes line) with
      | some ds => if jobId ds then QueuedSlice.job else QueuedSlice.none
      | none => QueuedSlice.none
  else QueuedSlice.none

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

def waitingLen : Nat := 10
def reasonLen : Nat := 33

inductive QueuedSlice where
  | none
  | job
  | panic
  deriving DecidableEq

-- waitingBytes and reasonBytes are the bytes of waiting and reason in zig/worker_status.zig.
def waitingBytes : List Nat :=
  [115, 114, 117, 110, 58, 32, 106, 111, 98, 32]

def reasonBytes : List Nat :=
  [32, 113, 117, 101, 117, 101, 100, 32, 97, 110, 100, 32, 119, 97, 105, 116, 105, 110, 103, 32, 102, 111, 114, 32, 114, 101, 115, 111, 117, 114, 99, 101, 115]

def hasWaiting (line : List Nat) : Bool :=
  line.take waitingLen == waitingBytes

def hasReason (line : List Nat) : Bool :=
  line.length ≥ reasonLen && line.drop (line.length - reasonLen) == reasonBytes

def parseQueued (line : List Nat) : QueuedSlice :=
  if hasWaiting line && hasReason line then
    if line.length > waitingLen + reasonLen then QueuedSlice.job else QueuedSlice.none
  else QueuedSlice.none

def digitByte (d : Nat) : Nat :=
  48 + d

def queuedBytes (digits : List Nat) : List Nat :=
  waitingBytes ++ digits.map digitByte ++ reasonBytes

def emptyQueuedBytes : List Nat :=
  waitingBytes ++ reasonBytes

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

inductive Decision where
  | refused
  | agent
  | units
  deriving DecidableEq, Repr

def isAsciiAlnum (c : Char) : Bool :=
  decide (('0' ≤ c ∧ c ≤ '9') ∨ ('A' ≤ c ∧ c ≤ 'Z') ∨ ('a' ≤ c ∧ c ≤ 'z'))

def isPlain (c : Char) : Bool :=
  isAsciiAlnum c || c == '.' || c == '_' || c == '-'

def stemOf (raw : List Char) : List Char :=
  raw.map fun c => if isPlain c then c else '_'

def workerName (raw : List Char) : List Char :=
  let cleaned := stemOf raw
  let named :=
    match cleaned with
    | [] => ['n']
    | c :: _ => if isAsciiAlnum c then cleaned else 'n' :: cleaned
  named.take 64

def pullWorker (_pull : Bool) (_raw : List Char) : Decision :=
  Decision.agent

def idPlus : List Char := "pr-1234.rome+gpu".toList
def idColon : List Char := "pr-1234.rome:gpu".toList
def idAt : List Char := "pr-1234.rome@gpu".toList
def idUnder : List Char := "pr-1234.rome_gpu".toList

theorem rewritten_run_id_is_refused :
    workerName idPlus = idUnder
      ∧ workerName idColon = idUnder
      ∧ workerName idAt = idUnder
      ∧ workerName idUnder = idUnder
      ∧ workerName (List.replicate 65 'a') = List.replicate 64 'a'
      ∧ workerName "run/7-cpu".toList = "run_7-cpu".toList
      ∧ workerName "/x".toList = "n_x".toList
      ∧ workerName (List.replicate 64 'a') = List.replicate 64 'a'
      ∧ workerName idPlus != idPlus
      ∧ pullWorker true idPlus = Decision.refused
      ∧ pullWorker true idColon = Decision.refused
      ∧ pullWorker true idAt = Decision.refused
      ∧ pullWorker true (List.replicate 65 'a') = Decision.refused
      ∧ pullWorker true idUnder = Decision.agent
      ∧ pullWorker true (List.replicate 64 'a') = Decision.agent
      ∧ pullWorker false idPlus = Decision.agent := by
  decide +revert

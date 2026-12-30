inductive Store where
  | file
  | source
  deriving DecidableEq, Repr

structure Seed where
  store : Store
  bytes : List Nat
  deriving DecidableEq, Repr

def moveToSource (s : Seed) : Seed :=
  ⟨.source, s.bytes⟩

def raw (s : Seed) : List Nat :=
  match s.store with
  | .file => s.bytes
  | .source => s.bytes

def framed (xs : List Nat) : List Nat :=
  xs.length :: xs

def paired (a b : Seed) : List Nat :=
  framed (raw a) ++ framed (raw b)

def replayed (corpus : List Seed) : List (List Nat) :=
  corpus.map raw

inductive FileName where
  | plain
  | binary
  deriving DecidableEq, Repr

inductive Content where
  | text
  | binary
  deriving DecidableEq, Repr

inductive Entry where
  | file (name : FileName) (content : Content)
  | other
  deriving DecidableEq, Repr

def checkFile (f : Entry) : Bool :=
  match f with
  | .file .plain .text => true
  | .file .plain .binary => false
  | .file .binary _ => false
  | .other => false

def checkDir (entries : List Entry) : Bool :=
  entries.all checkFile

def runsStart (runs : Nat) (entries : List Entry) : List Bool :=
  true :: List.replicate (runs - 1) (checkDir entries)

def sample : List Nat := [105, 110, 0, 112]

def good : Entry := .file .plain .text

theorem every_run_waits_for_corpus :
    runsStart 3 [good, .file .plain .binary] = [false, false, false] ∧ runsStart 3 [good] = [true, true, true] := by
  decide

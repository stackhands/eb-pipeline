inductive Arg where
  | text
  | other
  deriving DecidableEq, Repr

inductive EnvSpec where
  | absent
  | notObject
  | good
  | bad
  | goodThenBad
  deriving DecidableEq, Repr

inductive Held where
  | released
  | held
  | handed
  deriving DecidableEq, Repr

inductive FileRead where
  | missing
  | notRegular
  | empty
  | full
  deriving DecidableEq, Repr

inductive LogCount where
  | absent
  | unfinished
  | complete
  deriving DecidableEq, Repr

inductive DigestOut where
  | failed
  | refused
  | digest
  deriving DecidableEq, Repr

structure DigestState where
  logText : Held
  hashFile : Held
  osError : Held
  result : Held
  out : DigestOut
  deriving DecidableEq, Repr

def readSucceeded : FileRead → Bool
  | .empty | .full => true
  | .missing | .notRegular => false

def formatsOsError : FileRead → Bool
  | .missing => true
  | .notRegular | .empty | .full => false

def countAbsent : LogCount → Bool
  | .absent => true
  | .unfinished | .complete => false

def countComplete : LogCount → Bool
  | .complete => true
  | .absent | .unfinished => false

def hashEmpty : FileRead → Bool
  | .empty => true
  | .missing | .notRegular | .full => false

def releaseOwned (release owned : Bool) : Held :=
  if owned && !release then .held else .released

def digestRun (releaseLog releaseHash releaseOs hand : Bool)
    (log : FileRead) (count : LogCount) (hashes : FileRead) : DigestState :=
  let result : Held := if hand then .handed else .released
  if !readSucceeded log then
    { logText := .released, hashFile := .released,
      osError := releaseOwned releaseOs (formatsOsError log),
      result := result, out := .failed }
  else if countAbsent count then
    { logText := releaseOwned releaseLog true, hashFile := .released, osError := .released,
      result := result, out := .failed }
  else if !countComplete count then
    { logText := releaseOwned releaseLog true, hashFile := .released, osError := .released,
      result := result, out := .refused }
  else if !readSucceeded hashes then
    { logText := releaseOwned releaseLog true, hashFile := .released,
      osError := releaseOwned releaseOs (formatsOsError hashes),
      result := result, out := .failed }
  else if hashEmpty hashes then
    { logText := releaseOwned releaseLog true, hashFile := releaseOwned releaseHash true, osError := .released,
      result := result, out := .refused }
  else
    { logText := releaseOwned releaseLog true, hashFile := releaseOwned releaseHash true, osError := .released,
      result := result, out := .digest }

def digestModel (log : FileRead) (count : LogCount) (hashes : FileRead) : DigestState :=
  digestRun true false true true log count hashes

theorem digest_releases_hash_file (l h : FileRead) (c : LogCount) :
    (digestModel l c h).hashFile = .released := by
  cases l <;> cases h <;> cases c <;> decide

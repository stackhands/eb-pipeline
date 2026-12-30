/-
  Shared vocabulary for the fuzz input theorems.
  The challenge modules and FuzzInputs import this file
  so both elaborate the same declarations.
  gate and leaves model staysInside in zig/fuzz_scratch.zig.
  writeJson models writeJsonString in zig/common.zig.
  fromHex models fromHex32 in zig/attest.zig.
  readExit models parseReport in zig/batch.zig.
  trimTail models the trailing trim of trimUnicode in zig/list.zig.
  itemModel models the release of argv and env_map in parseItem in zig/batch.zig.
  digestModel models the release of the log text, the hash file and a formatted OS error in digestFromLog in zig/resume.zig.
  archiveCheck models check in zig/cvmfs_archive.zig for plain and gzip archives.
  splitArgsModel models splitArgs in zig/list.zig.
  shellParse models Shell.parse in zig/completions.zig.
  lmodParse models parseLmodJson in zig/exec.zig.
  lockDecide, lockRunId, lockStamp, lockAttest and lockRendering model decide,
  identity, attestAgrees and sameRendering in zig/locked.zig.
-/

inductive Part where
  | down
  | up
  | here
  | link
  deriving DecidableEq, Repr

structure Req where
  nul : Bool
  absolute : Bool
  parts : List Part
  deriving DecidableEq, Repr

def walk (refuseLink : Bool) (depth : Nat) : List Part → Option Nat
  | [] => some depth
  | .down :: rest => walk refuseLink (depth + 1) rest
  | .here :: rest => walk refuseLink depth rest
  | .link :: rest => if refuseLink then none else walk refuseLink (depth + 1) rest
  | .up :: rest => if depth = 0 then none else walk refuseLink (depth - 1) rest

def gate (refuseLink : Bool) (r : Req) : Bool :=
  !r.nul && !r.absolute && (walk refuseLink 0 r.parts).isSome

def escapes (depth : Nat) : List Part → Bool
  | [] => false
  | .down :: rest => escapes (depth + 1) rest
  | .here :: rest => escapes depth rest
  | .link :: _ => true
  | .up :: rest => depth == 0 || escapes (depth - 1) rest

def leaves (r : Req) : Bool :=
  r.nul || r.absolute || escapes 0 r.parts

def hasLink (parts : List Part) : Bool :=
  parts.any (fun p => p == .link)

inductive Byte where
  | plain
  | quote
  | slash
  | ctrl
  deriving DecidableEq, Repr

inductive Tok where
  | raw : Byte → Tok
  | esc : Byte → Tok
  deriving DecidableEq, Repr

def encodeByte (b : Byte) : Tok :=
  match b with
  | .plain => .raw .plain
  | other => .esc other

def decodeTok (t : Tok) : Byte :=
  match t with
  | .raw b => b
  | .esc b => b

def writeJson (s : List Byte) : List Tok := s.map encodeByte

def readJson (t : List Tok) : List Byte := t.map decodeTok

inductive Nibble where
  | zero
  | nine
  | a
  | f
  deriving DecidableEq, Repr

inductive HexChar where
  | digit : Nibble → HexChar
  | upper
  deriving DecidableEq, Repr

def hexChar (n : Nibble) : HexChar := .digit n

def fromHexChar (c : HexChar) : Option Nibble :=
  match c with
  | .digit n => some n
  | .upper => none

def fromHex (cs : List HexChar) : Option (List Nibble) :=
  cs.mapM fromHexChar

inductive Code where
  | below
  | min
  | zero
  | max
  | above
  deriving DecidableEq, Repr

def fitsI32 (c : Code) : Bool :=
  match c with
  | .min | .zero | .max => true
  | .below | .above => false

def readExit (c : Code) : Option Code :=
  if fitsI32 c then some c else none

inductive Mode where
  | debug
  | safe
  | fast
  | small
  deriving DecidableEq, Repr

def fuzzMode : Mode := .safe

def fuzzLimit : Nat := 1000

def replay (corpus : List Nat) : List Nat := corpus ++ [0]

inductive Octet where
  | letter
  | space
  | lead2
  | nbsp
  | cont
  | lead3
  | bad
  deriving DecidableEq, Repr

def isContinuation : Octet → Bool
  | .nbsp | .cont => true
  | _ => false

def sequenceLength : Octet → Option Nat
  | .letter | .space => some 1
  | .lead2 => some 2
  | .lead3 => some 3
  | _ => none

def walkBack (cand : List Octet) : List Octet → List Octet × List Octet
  | [] => (cand, [])
  | b :: rest =>
    if isContinuation (cand.headD b) then walkBack (b :: cand) rest
    else (cand, b :: rest)

def tailCandidate : List Octet → List Octet × List Octet
  | [] => ([], [])
  | last :: earlier => walkBack [last] earlier

def lengthMatches : List Octet → Bool
  | [] => false
  | lead :: rest => sequenceLength lead == some (rest.length + 1)

def validCodePoint : List Octet → Bool
  | [.letter] => true
  | [.space] => true
  | [.lead2, .nbsp] => true
  | [.lead2, .cont] => true
  | [.lead3, a, b] => isContinuation a && isContinuation b
  | _ => false

def whitespaceCodePoint : List Octet → Bool
  | [.space] => true
  | [.lead2, .nbsp] => true
  | _ => false

inductive Trimmed where
  | aborted
  | kept : List Octet → Trimmed
  deriving DecidableEq, Repr

def Trimmed.isAborted : Trimmed → Bool
  | .aborted => true
  | .kept _ => false

def trimRev : Nat → List Octet → Trimmed
  | 0, rev => .kept rev.reverse
  | fuel + 1, rev =>
    match rev with
    | [] => .kept []
    | _ =>
      let split := tailCandidate rev
      let cand := split.1
      if !lengthMatches cand then .kept rev.reverse
      else if validCodePoint cand && whitespaceCodePoint cand then trimRev fuel split.2
      else .kept rev.reverse

def trimTail (s : List Octet) : Trimmed := trimRev s.length s.reverse

def invalidTail (s : List Octet) : Bool :=
  match s with
  | [] => false
  | _ => !validCodePoint (tailCandidate s.reverse).1

def keepsInvalid (s : List Octet) : Bool :=
  !(trimTail s).isAborted && (!invalidTail s || trimTail s == .kept s)

inductive Space where
  | ascii
  | nbsp
  deriving DecidableEq, Repr

def spaceBytes : Space → List Octet
  | .ascii => [.space]
  | .nbsp => [.lead2, .nbsp]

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

inductive ItemOut where
  | rejected
  | accepted
  deriving DecidableEq, Repr

structure ItemState where
  argv : Held
  env : Held
  out : ItemOut
  deriving DecidableEq, Repr

def argvAccepted : List Arg → Bool
  | [] => true
  | .text :: rest => argvAccepted rest
  | .other :: _ => false

def argvOwned : List Arg → Bool
  | [] => false
  | .text :: _ => true
  | .other :: _ => false

def envAccepted : EnvSpec → Bool
  | .absent | .good => true
  | .notObject | .bad | .goodThenBad => false

def envOwned : EnvSpec → Bool
  | .good | .goodThenBad => true
  | .absent | .notObject | .bad => false

def itemHold (release hand owned : Bool) : ItemOut → Held
  | .rejected => if owned && !release then .held else .released
  | .accepted => if !owned then .released else if hand then .handed else .released

def itemRun (releaseArgv releaseEnv hand : Bool) (argv : List Arg) (env : EnvSpec) : ItemState :=
  let argvOk := argvAccepted argv
  let out : ItemOut := if argvOk && envAccepted env then .accepted else .rejected
  { argv := itemHold releaseArgv hand (argvOwned argv) out,
    env := itemHold releaseEnv hand (argvOk && envOwned env) out,
    out := out }

def itemModel (argv : List Arg) (env : EnvSpec) : ItemState :=
  itemRun true true true argv env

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
  digestRun true true true true log count hashes

inductive EnvKey where
  | a
  | b
  deriving DecidableEq, Repr

inductive EnvVal where
  | one
  | two
  deriving DecidableEq, Repr

structure EnvPut where
  key : EnvKey
  val : EnvVal
  deriving DecidableEq, Repr

structure EnvPutState where
  spareKey : Held
  replacedVal : Held
  keptKey : Held
  keptVal : Held
  latest : EnvVal
  entries : Nat
  deriving DecidableEq, Repr

def envPutRun (releaseSpare releaseOld keepLatest : Bool) (first second : EnvPut) : EnvPutState :=
  if first.key == second.key then
    { spareKey := if releaseSpare then .released else .held,
      replacedVal := if releaseOld then .released else .held,
      keptKey := .handed,
      keptVal := .handed,
      latest := if keepLatest then second.val else first.val,
      entries := 1 }
  else
    { spareKey := .handed,
      replacedVal := .handed,
      keptKey := .handed,
      keptVal := .handed,
      latest := second.val,
      entries := 2 }

def envPutModel (first second : EnvPut) : EnvPutState :=
  envPutRun true true true first second

inductive Tar where
  | valid
  | broken
  deriving DecidableEq, Repr

inductive Packed where
  | plain : Tar → Packed
  | gzip : Tar → Packed
  | notGzip
  | gzipTrailing : Tar → Packed
  deriving DecidableEq, Repr

inductive Named where
  | tar
  | tarGz
  deriving DecidableEq, Repr

def archiveRun (gzipAgrees refuseNotGzip refuseTrailing : Bool) (name : Named) : Packed → Bool
  | .plain t => name == .tar && t == .valid
  | .gzip t => name == .tarGz && gzipAgrees && t == .valid
  | .notGzip => !refuseNotGzip
  | .gzipTrailing _ => !refuseTrailing

def archiveCheck (name : Named) (p : Packed) : Bool := archiveRun true true true name p

inductive ArgByte where
  | plain
  | space
  | quote
  deriving DecidableEq, Repr

def plainToken : List ArgByte → Bool
  | [] => false
  | .plain :: rest => rest.all (fun b => b == .plain)
  | _ :: _ => false

def flushWord (cur : List ArgByte) (out : List (List ArgByte)) : List (List ArgByte) :=
  if cur.isEmpty then out else out ++ [cur]

def splitRun (cutPlain : Bool) (cur : List ArgByte) (out : List (List ArgByte)) : List ArgByte → List (List ArgByte)
  | [] => flushWord cur out
  | .space :: rest => splitRun cutPlain [] (flushWord cur out) rest
  | .plain :: rest =>
    if cutPlain then splitRun cutPlain [] (flushWord cur out ++ [[.plain]]) rest
    else splitRun cutPlain (cur ++ [.plain]) out rest
  | .quote :: rest => splitRun cutPlain (cur ++ [.quote]) out rest

def splitArgsModel (s : List ArgByte) : List (List ArgByte) := splitRun false [] [] s

inductive ShellName where
  | bash
  | zsh
  | fish
  | other
  deriving DecidableEq, Repr

def shellRun (acceptOther : Bool) : ShellName → Option ShellName
  | .bash => some .bash
  | .zsh => some .zsh
  | .fish => some .fish
  | .other => if acceptOther then some .other else none

def shellParse (s : ShellName) : Option ShellName := shellRun false s

inductive LmodDoc where
  | status
  | noStatus
  | notObject
  deriving DecidableEq, Repr

def lmodRun (acceptNoStatus : Bool) : LmodDoc → Bool
  | .status => true
  | .noStatus => acceptNoStatus
  | .notObject => false

def lmodParse (d : LmodDoc) : Bool := lmodRun false d

inductive LockVerdict where
  | proceed
  | refuse
  deriving DecidableEq, Repr

def lockDecide (locked samePlan attestOk : Bool) : LockVerdict :=
  if !locked then LockVerdict.proceed
  else if samePlan && attestOk then LockVerdict.proceed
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

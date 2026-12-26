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
      if !lengthMatches cand then .aborted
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

theorem trim_keeps_invalid_tail (x y z : Octet) :
    keepsInvalid [x] = true ∧ keepsInvalid [x, y] = true ∧ keepsInvalid [x, y, z] = true := by
  cases x <;> cases y <;> cases z <;> decide

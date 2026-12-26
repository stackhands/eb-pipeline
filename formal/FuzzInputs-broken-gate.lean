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
  !r.nul && (walk refuseLink 0 r.parts).isSome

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

theorem scratch_gate_stays_inside (nul absolute : Bool) (x y z : Part) :
    gate true ⟨nul, absolute, [x, y, z]⟩ = true → leaves ⟨nul, absolute, [x, y, z]⟩ = false := by
  cases nul <;> cases absolute <;> cases x <;> cases y <;> cases z <;> decide

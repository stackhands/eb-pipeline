structure Var where
  name : Nat
  before : Option Nat
  after : Option Nat
  secret : Bool
  deriving DecidableEq, Repr

structure Change where
  name : Nat
  before : Option Nat
  after : Option Nat
  withheld : Bool
  deriving DecidableEq, Repr

def changed (v : Var) : Bool := v.before != v.after

def record (v : Var) : Change :=
  if v.secret then (Change.mk v.name none none true) else (Change.mk v.name v.before v.after false)

def diff (vs : List Var) : List Change := (vs.filter changed).map record

def result (envDiff : Bool) (vs : List Var) : Option (List Change) :=
  if envDiff then some (diff vs) else none

def accepts (envDiff hasResult dryRun : Bool) : Bool := !envDiff || (hasResult && !dryRun)

inductive Segment where
  | pass
  | key
  | auth
  | author
  | askpass
  | keyboard
  | token
  | dbpassword
  | apikey
  | db
  | api
  | basic
  | git
  | config
  | name
  | ssh
  | sock
  | digit
  deriving DecidableEq, Repr

def markedSegment : Segment → Bool
  | .token => true
  | .dbpassword => true
  | .apikey => true
  | _ => false

def secretSegment : Segment → Bool
  | .pass => true
  | .key => true
  | .auth => true
  | _ => false

def ordinaryName (segs : List Segment) : Bool :=
  decide (segs = [.ssh, .auth, .sock]) || decide (segs = [.git, .config, .key, .digit])

def secretName (segs : List Segment) : Bool :=
  segs.any markedSegment || (!ordinaryName segs && segs.any secretSegment)

def named (n : Nat) (segs : List Segment) (before after : Option Nat) : Var :=
  Var.mk n before after (secretName segs)

def sample : List Var :=
  [(Var.mk 0 (some 1) (some 1) false),
   (named 1 [.git, .author, .name] (some 1) (some 2)),
   (Var.mk 2 none (some 3) false),
   (Var.mk 3 (some 4) none false),
   (named 4 [.api, .key] (some 5) (some 6)),
   (Var.mk 5 (some 7) (some 7) true)]

inductive UrlChar where
  | text
  | colon
  | slash
  | question
  | hash
  | atSign
  | quote
  | dquote
  | space
  | tab
  | newline
  | cr
  | other
  deriving DecidableEq, Repr

def authorityEnd : UrlChar → Bool
  | .slash => true
  | .question => true
  | .hash => true
  | _ => false

def authorityHasAt : List UrlChar → Bool
  | [] => false
  | .atSign :: _ => true
  | c :: rest => !authorityEnd c && authorityHasAt rest

def hasUserinfo : List UrlChar → Bool
  | [] => false
  | .colon :: .slash :: .slash :: rest => authorityHasAt rest || hasUserinfo rest
  | _ :: rest => hasUserinfo rest

def userUrl (c : UrlChar) : List UrlChar :=
  [.text, .colon, .slash, .slash, .text, .colon, .text, c, .text, .atSign, .text, .slash, .text]

def insideChars : List UrlChar := [.text, .colon, .quote, .dquote, .space, .tab, .newline, .cr, .other]

def delimChars : List UrlChar := [.slash, .question, .hash]

def secondUrl : List UrlChar := userUrl .slash ++ userUrl .quote

def urlVar (n : Nat) (v : List UrlChar) : Var := Var.mk n (some 1) (some 2) (hasUserinfo v)

theorem url_user_part_has_no_end_byte :
    insideChars.map (fun c => hasUserinfo (userUrl c)) = [true, true, true, true, true, true, true, true, true] ∧
      delimChars.map (fun c => hasUserinfo (userUrl c)) = [true, true, true] ∧
      [hasUserinfo secondUrl, hasUserinfo [.text, .atSign, .text], hasUserinfo [.text, .atSign, .text, .colon, .slash, .slash, .text], hasUserinfo []] = [true, false, false, false] ∧
      diff [urlVar 0 (userUrl .quote), urlVar 1 (userUrl .question), urlVar 2 [.text, .atSign, .text, .colon, .slash, .slash, .text]] = [Change.mk 0 none none true, Change.mk 1 none none true, Change.mk 2 (some 1) (some 2) false] := by
  decide

inductive LineStatus where
  | success
  | failed
  | other
  deriving DecidableEq

def unfinished : List LineStatus → Nat
  | [] => 0
  | LineStatus.success :: rest => unfinished rest
  | _ :: rest => unfinished rest + 1

def successCount : List LineStatus → Nat
  | [] => 0
  | LineStatus.success :: rest => successCount rest + 1
  | _ :: rest => successCount rest

def listed (showLines readable : Bool) (ps : List LineStatus) : Nat :=
  if showLines && readable then unfinished ps + 1 else 0

def textLines (showLines readable : Bool) (ps : List LineStatus) : Nat :=
  listed showLines readable ps

def jsonLines (showLines readable : Bool) (ps : List LineStatus) : Nat :=
  listed showLines readable ps

def sample : List LineStatus :=
  [LineStatus.success, LineStatus.failed, LineStatus.other]

theorem lines_match_unfinished :
    listed true true sample = unfinished sample ∧ listed true true sample = 2 := by
  decide

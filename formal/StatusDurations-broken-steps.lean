inductive Raw where
  | absent
  | nullValue
  | finite (tenths : Int)
  | nonFinite
  | wrongType
  deriving DecidableEq, Repr

inductive Shown where
  | dash
  | invalid
  | seconds (tenths : Nat)
  deriving DecidableEq, Repr

def countedLimit : Int := 184467440737095516160

def fits (n : Int) : Bool := decide (0 ≤ n) && decide (n < countedLimit)

def classify : Raw → Shown
  | .absent => .dash
  | .nullValue => .dash
  | .finite n => if fits n then .seconds n.toNat else .invalid
  | .nonFinite => .invalid
  | .wrongType => .invalid

inductive Line where
  | run
  | target (shown : Shown)
  | step (name : Nat) (shown : Shown)
  | package (name : Nat) (shown : Option Shown)
  deriving DecidableEq, Repr

def render (durations lines : Bool) (total : Raw) (phases packages : List (Nat × Raw)) : List Line :=
  [.run, .target (classify total)] ++
  (if durations then (phases.filter (fun p => classify p.2 != .dash)).map (fun p => Line.step p.1 (classify p.2)) else []) ++
  (if lines then packages.map (fun p => Line.package p.1 (if durations then some (classify p.2) else none)) else [])

def accepts (durations compare : Bool) : Bool := !(durations && compare)

def samplePhases : List (Nat × Raw) :=
  [(0, .finite 125), (1, .finite 650), (2, .absent), (3, .wrongType)]

def samplePackages : List (Nat × Raw) :=
  [(7, .finite 32), (8, .nullValue)]

theorem durations_list_every_step :
    render true false .absent samplePhases samplePackages = [.run, .target .dash, .step 0 (.seconds 125), .step 1 (.seconds 650), .step 2 .dash, .step 3 .invalid] := by
  decide

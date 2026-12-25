def jobId (digits : List Nat) : Bool :=
  match digits with
  | [] => false
  | head :: _ =>
    decide (head ≠ 0) && decide (digits.length ≤ 20) && digits.all (fun d => decide (d < 10))

def stepDigits (digits : List Nat) : Bool :=
  decide (digits = [0]) || jobId digits

inductive Step where
  | digits (d : List Nat)
  | batch
  | extern
  | interactive
  | dash
  deriving DecidableEq

def stepOk : Step → Bool
  | Step.digits d => stepDigits d
  | Step.batch => true
  | Step.extern => true
  | Step.interactive => true
  | Step.dash => true

inductive Line where
  | queued (id : List Nat)
  | started (id : List Nat) (step : Step)
  | anchor
  | extra
  deriving DecidableEq

inductive Parsed where
  | queued
  | started
  deriving DecidableEq

def parse : Line → Option Parsed
  | Line.queued id => if jobId id then some Parsed.queued else none
  | Line.started id step => if jobId id && stepOk step then some Parsed.started else none
  | Line.anchor => some Parsed.started
  | Line.extra => none

theorem parse_keeps_the_worker_and_drops_the_anchor :
    jobId [1, 0, 4] = true
    ∧ jobId [0, 1, 0, 4] = false
    ∧ jobId [] = false
    ∧ jobId (List.replicate 20 1) = true
    ∧ jobId (List.replicate 21 1) = false
    ∧ stepOk (Step.digits [0]) = true
    ∧ stepOk Step.batch = true
    ∧ stepOk Step.extern = true
    ∧ stepOk Step.interactive = true
    ∧ stepOk Step.dash = true
    ∧ stepOk (Step.digits [0, 1]) = false
    ∧ parse (Line.queued [1, 0, 4]) = some Parsed.queued
    ∧ parse (Line.started [1, 0, 4] (Step.digits [0])) = some Parsed.started
    ∧ parse (Line.queued [0, 1, 0, 4]) = none
    ∧ parse Line.anchor = none
    ∧ parse Line.extra = none := by
  decide

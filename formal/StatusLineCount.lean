/-
  Data invariants for unfinishedCount, statusTextWith and statusJsonWith in zig/summary.zig.
  statusJsonWith in zig/summary.zig uses the same count.
  other is every package status other than success and failed.
-/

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
  if showLines && readable then unfinished ps else 0

def textLines (showLines readable : Bool) (ps : List LineStatus) : Nat :=
  listed showLines readable ps

def jsonLines (showLines readable : Bool) (ps : List LineStatus) : Nat :=
  listed showLines readable ps

def sample : List LineStatus :=
  [LineStatus.success, LineStatus.failed, LineStatus.other]

theorem lines_match_unfinished :
    listed true true sample = unfinished sample ∧ listed true true sample = 2 := by
  decide

theorem flag_off_lists_zero :
    listed false true sample = 0 := by
  decide

theorem unreadable_lists_zero :
    listed true false sample = 0 ∧ listed false false sample = 0 := by
  decide

theorem success_adds_zero :
    unfinished [LineStatus.failed, LineStatus.success] = unfinished [LineStatus.failed] := by
  decide

theorem other_adds_one :
    unfinished [LineStatus.success, LineStatus.other] = unfinished [LineStatus.success] + 1 ∧
      unfinished [LineStatus.failed] = 1 ∧
        unfinished [LineStatus.other] = 1 := by
  decide

theorem partition_three :
    unfinished sample + successCount sample = 3 := by
  decide

theorem text_matches_json (showLines readable : Bool) (ps : List LineStatus) :
    textLines showLines readable ps = jsonLines showLines readable ps := by
  rfl

theorem unfinished_at_most_length :
    unfinished sample ≤ sample.length ∧ unfinished [LineStatus.success, LineStatus.success] = 0 := by
  decide

theorem counts_partition_all (ps : List LineStatus) :
    unfinished ps + successCount ps = ps.length := by
  induction ps with
  | nil => rfl
  | cons head tail ih =>
    cases head <;> simp [unfinished, successCount] <;> omega

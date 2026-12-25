inductive LogLine where
  | quiet
  | started
  deriving DecidableEq

def remindAfterScan (due queued started : Bool) (_line : LogLine) : Bool :=
  due && queued && !started

theorem started_line_suppresses_a_due_reminder :
    remindAfterScan true true false LogLine.started = false
    ∧ remindAfterScan true true false LogLine.quiet = true := by
  decide

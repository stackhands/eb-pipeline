def nsPerMin : Nat := 60 * 1000000000

def remindEvery : Nat := 14 * nsPerMin

def minutesDue (queued started : Bool) (now queuedAt next : Nat) : Option Nat :=
  if !queued || started || now < next then none else some ((now - queuedAt) / nsPerMin)

theorem reminder_minutes_follow_the_monotonic_clock :
    remindEvery = 15 * 60 * 1000000000
    ∧ minutesDue true false (1 + remindEvery) 1 (1 + remindEvery) = some 15
    ∧ minutesDue true false (1 + 2 * remindEvery) 1 (1 + 2 * remindEvery) = some 30
    ∧ minutesDue true false remindEvery 1 (1 + remindEvery) = none
    ∧ minutesDue true true (1 + 9 * remindEvery) 1 (1 + remindEvery) = none
    ∧ minutesDue false false (1 + remindEvery) 1 (1 + remindEvery) = none := by
  decide

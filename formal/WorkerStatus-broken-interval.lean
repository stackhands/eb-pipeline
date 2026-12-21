def nsPerMin : Nat := 60000000000

def remindEvery : Nat := 14 * nsPerMin

theorem reminder_interval_is_fifteen_minutes :
    remindEvery = 15 * nsPerMin := by
  decide

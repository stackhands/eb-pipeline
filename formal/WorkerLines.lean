import ComparatorChallenges.WorkerLinesModel

theorem reminder_minutes_follow_the_monotonic_clock :
    remindEvery = 15 * 60 * 1000000000
    ∧ minutesDue true false (1 + remindEvery) 1 (1 + remindEvery) = some 15
    ∧ minutesDue true false (1 + 2 * remindEvery) 1 (1 + 2 * remindEvery) = some 30
    ∧ minutesDue true false remindEvery 1 (1 + remindEvery) = none
    ∧ minutesDue true true (1 + 9 * remindEvery) 1 (1 + remindEvery) = none
    ∧ minutesDue false false (1 + remindEvery) 1 (1 + remindEvery) = none := by
  decide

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

theorem wraps_is_the_live_slurm_handshake :
    wraps [Arg.other, Arg.status, Arg.dash, Arg.other] = true
    ∧ wraps [Arg.other, Arg.other] = false
    ∧ wraps [Arg.other, Arg.status] = false
    ∧ wraps [] = false := by
  decide

theorem started_line_suppresses_a_due_reminder :
    remindAfterScan true true false LogLine.started = false
    ∧ remindAfterScan true true false LogLine.quiet = true := by
  decide

theorem queued_line_without_a_job_is_ignored :
    waitingLen = 10
    ∧ reasonLen = 33
    ∧ queuedSlice 42 true true = QueuedSlice.none
    ∧ queuedSlice 43 true true = QueuedSlice.none
    ∧ queuedSlice 44 true true = QueuedSlice.job
    ∧ queuedSlice 44 false true = QueuedSlice.none
    ∧ queuedSlice 44 true false = QueuedSlice.none := by
  decide

theorem queued_slice_starts_before_it_ends :
    waitingLen + reasonLen - 1 = 42
    ∧ sliceEnd (waitingLen + reasonLen - 1) = 9
    ∧ waitingLen > sliceEnd (waitingLen + reasonLen - 1)
    ∧ sliceEnd (waitingLen + reasonLen) = waitingLen
    ∧ sliceEnd (waitingLen + reasonLen + 1) = 11
    ∧ waitingLen < sliceEnd (waitingLen + reasonLen + 1)
    ∧ (List.range 80).all guardMatchesSlice = true := by
  decide

theorem queued_slice_still_needs_a_job_id :
    acceptQueued (queuedSlice 44 true true) [1] = some Parsed.queued
    ∧ acceptQueued (queuedSlice 44 true true) [0] = none
    ∧ acceptQueued (queuedSlice 42 true true) [1] = none
    ∧ acceptQueued (queuedSlice 43 true true) [] = none
    ∧ acceptQueued (queuedSlice 45 true true) [1, 0] = some Parsed.queued
    ∧ acceptQueued (queuedSlice 45 true true) [0, 1] = none := by
  decide

theorem bare_queued_line_is_ignored :
    waitingBytes = [115, 114, 117, 110, 58, 32, 106, 111, 98, 32]
    ∧ reasonBytes = [32, 113, 117, 101, 117, 101, 100, 32, 97, 110, 100, 32, 119, 97, 105, 116, 105, 110, 103, 32, 102, 111, 114, 32, 114, 101, 115, 111, 117, 114, 99, 101, 115]
    ∧ waitingBytes.length = waitingLen
    ∧ reasonBytes.length = reasonLen
    ∧ bareQueuedBytes.length = 42
    ∧ hasWaiting bareQueuedBytes = true
    ∧ hasReason bareQueuedBytes = true
    ∧ bareQueuedBytes.length - reasonLen = 9
    ∧ waitingLen > bareQueuedBytes.length - reasonLen
    ∧ parseQueued bareQueuedBytes = QueuedSlice.none
    ∧ emptyQueuedBytes.length = 43
    ∧ hasWaiting emptyQueuedBytes = true
    ∧ hasReason emptyQueuedBytes = true
    ∧ parseQueued emptyQueuedBytes = QueuedSlice.none
    ∧ overlapDisagrees 33 = true
    ∧ overlapDisagrees 34 = true
    ∧ overlapDisagrees 35 = true
    ∧ overlapDisagrees 36 = true
    ∧ overlapDisagrees 37 = true
    ∧ overlapDisagrees 38 = true
    ∧ overlapDisagrees 39 = true
    ∧ overlapDisagrees 40 = true
    ∧ overlapDisagrees 41 = true
    ∧ overlapDisagrees 42 = false
    ∧ overlapDisagrees 43 = false := by
  decide

theorem queued_id_follows_job_id :
    parseQueued (queuedBytes [1]) = QueuedSlice.job
    ∧ (queuedBytes [1]).length = 44
    ∧ parseQueued (queuedBytes [0]) = QueuedSlice.none
    ∧ (queuedBytes [0]).length = 44
    ∧ parseQueued (queuedBytes [1, 0, 4]) = QueuedSlice.job
    ∧ queuedBytes [1, 0, 4] = waitingBytes ++ [49, 48, 52] ++ reasonBytes
    ∧ (queuedBytes [1, 0, 4]).length = 46
    ∧ parseQueued (queuedBytes [0, 1, 0, 4]) = QueuedSlice.none
    ∧ (queuedBytes [0, 1, 0, 4]).length = 47
    ∧ parseQueued (queuedBytes (List.replicate 20 1)) = QueuedSlice.job
    ∧ (queuedBytes (List.replicate 20 1)).length = 63
    ∧ parseQueued (queuedBytes (List.replicate 21 1)) = QueuedSlice.none
    ∧ (queuedBytes (List.replicate 21 1)).length = 64
    ∧ parseQueued (waitingBytes ++ [97] ++ reasonBytes) = QueuedSlice.none
    ∧ (waitingBytes ++ [97] ++ reasonBytes).length = 44
    ∧ parseQueued emptyQueuedBytes = QueuedSlice.none := by
  decide

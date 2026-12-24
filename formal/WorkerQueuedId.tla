---- MODULE WorkerQueuedId ----
\* Models parse in zig/worker_status.zig on the queued branch.
\* The 42-byte line is ignored, and a job id is the bytes between the markers.
EXTENDS Naturals

CONSTANTS Guard, DropValid, AcceptInvalid

VARIABLES line, outcome

vars == <<line, outcome>>

Lines == {
  [name |-> "bare", len |-> 42, valid |-> FALSE],
  [name |-> "empty", len |-> 43, valid |-> FALSE],
  [name |-> "digit", len |-> 44, valid |-> TRUE],
  [name |-> "zero", len |-> 44, valid |-> FALSE],
  [name |-> "word", len |-> 44, valid |-> FALSE],
  [name |-> "job104", len |-> 46, valid |-> TRUE],
  [name |-> "lead", len |-> 47, valid |-> FALSE],
  [name |-> "long", len |-> 63, valid |-> TRUE],
  [name |-> "over", len |-> 64, valid |-> FALSE]
}

Init ==
  /\ line \in Lines
  /\ outcome = "unset"

Parse ==
  /\ outcome = "unset"
  /\ outcome' =
       IF line.name = "bare" THEN
         IF Guard THEN "none" ELSE "panic"
       ELSE IF line.valid THEN
         IF DropValid THEN "none" ELSE "job"
       ELSE IF line.name = "empty" THEN "none"
       ELSE IF AcceptInvalid THEN "job"
       ELSE "none"
  /\ UNCHANGED line

Done ==
  /\ outcome # "unset"
  /\ UNCHANGED vars

Next == Parse \/ Done

Spec == Init /\ [][Next]_vars

QueuedSliceIsSafe == outcome # "panic"

ValidJobIsKept ==
  (outcome # "unset" /\ line.valid) => outcome = "job"

InvalidJobIsDropped ==
  (outcome # "unset" /\ ~line.valid) => outcome = "none"
====

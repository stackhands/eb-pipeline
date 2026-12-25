---- MODULE WorkerScan ----
\* Models Watch.poll in zig/worker_status.zig.
\* The log line is applied before a reminder is decided.
EXTENDS Naturals

CONSTANTS RemindBeforeScan, NeverRemind

VARIABLES line, due, queued, polled, reminded

vars == <<line, due, queued, polled, reminded>>

Init ==
  /\ line \in {"empty", "start"}
  /\ due \in BOOLEAN
  /\ queued \in BOOLEAN
  /\ polled = FALSE
  /\ reminded = FALSE

Poll ==
  /\ ~polled
  /\ polled' = TRUE
  /\ reminded' =
       IF NeverRemind THEN FALSE
       ELSE IF RemindBeforeScan THEN due /\ queued
       ELSE due /\ queued /\ line # "start"
  /\ UNCHANGED <<line, due, queued>>

Done ==
  /\ polled
  /\ UNCHANGED vars

Next == Poll \/ Done

Spec == Init /\ [][Next]_vars

StartLineSuppressesReminder ==
  (polled /\ line = "start") => ~reminded

DueQueuedLineIsReminded ==
  (polled /\ line = "empty" /\ due /\ queued) => reminded
====

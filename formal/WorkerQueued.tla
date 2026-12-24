---- MODULE WorkerQueued ----
\* Models parse in zig/worker_status.zig for a queued Slurm line.
\* The slice is line[WaitingLen .. lineLen - ReasonLen].
\* A Zig slice panics when its start index is past its end index.
\* The guarded parse takes that slice only when the line is longer than the two markers.
\* A line shorter than 42 bytes cannot start with the 10-byte marker and end with the 33-byte marker.
EXTENDS Naturals

CONSTANTS Guard, DropJob, TakeEmpty

VARIABLES lineLen, starts, ends, outcome

vars == <<lineLen, starts, ends, outcome>>

WaitingLen == 10
ReasonLen == 33

Init ==
  /\ lineLen \in 40..46
  /\ starts \in BOOLEAN
  /\ ends \in BOOLEAN
  /\ (starts /\ ends) => (lineLen >= 42)
  /\ outcome = "unset"

Parse ==
  /\ outcome = "unset"
  /\ LET end == lineLen - ReasonLen
         inBounds == lineLen > WaitingLen + ReasonLen
     IN outcome' =
          IF ~(starts /\ ends) THEN "none"
          ELSE IF lineLen = WaitingLen + ReasonLen /\ TakeEmpty THEN "job"
          ELSE IF Guard /\ ~inBounds THEN "none"
          ELSE IF WaitingLen > end THEN "panic"
          ELSE IF WaitingLen = end THEN "none"
          ELSE IF DropJob THEN "none"
          ELSE "job"
  /\ UNCHANGED <<lineLen, starts, ends>>

Done ==
  /\ outcome # "unset"
  /\ UNCHANGED vars

Next == Parse \/ Done

Spec == Init /\ [][Next]_vars

QueuedLineIsSafe == outcome # "panic"

QueuedJobIsKept ==
  (outcome # "unset" /\ starts /\ ends /\ lineLen > WaitingLen + ReasonLen) => outcome = "job"

EmptyQueuedLineIsIgnored ==
  (outcome # "unset" /\ starts /\ ends /\ lineLen = WaitingLen + ReasonLen) => outcome = "none"
====

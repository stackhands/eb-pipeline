---- MODULE StatusCompareMissing ----
\* Models the missing-summary error of loadComparable and compareRuns in zig/summary.zig.
\* Stamp 2 is the newest log stamp, and stamp 1 is the named run.
\* report is the stamp the error names, 0 is no error, and -1 is an error that names no run.
EXTENDS Integers

CONSTANT DropStamp

VARIABLES phase, hasN, hasA, report

vars == <<phase, hasN, hasA, report>>

Init ==
    /\ phase = "compare"
    /\ hasN \in BOOLEAN
    /\ hasA \in BOOLEAN
    /\ report = 0

Compare ==
    /\ phase = "compare"
    /\ phase' = "done"
    /\ report' =
        IF ~hasN THEN 2
        ELSE IF ~hasA THEN (IF DropStamp THEN -1 ELSE 1)
        ELSE 0
    /\ UNCHANGED <<hasN, hasA>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Compare \/ Done

Spec == Init /\ [][Next]_vars

MissingSummaryNamesRun ==
    phase = "done" =>
        IF ~hasN THEN report = 2
        ELSE IF ~hasA THEN report = 1
        ELSE report = 0
====

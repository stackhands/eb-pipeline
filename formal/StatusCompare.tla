---- MODULE StatusCompare ----
\* Models differingPackages and compareRuns in zig/summary.zig.
\* Stamp 2 is the newest log stamp under the log root, and stamp 1 is older.
\* flag is last, problems, lines, or off, for --last, --problems-only, --lines, and neither.
EXTENDS FiniteSets

CONSTANT WriteResult
CONSTANT ReportSame
CONSTANT PickOlder
CONSTANT ApplyFlags

VARIABLES phase, files, same, differing, newest, named, flag

vars == <<phase, files, same, differing, newest, named, flag>>

Stamps == {1, 2}
Flags == {"last", "problems", "lines", "off"}

Init ==
    /\ phase = "compare"
    /\ files = {"summary.json"}
    /\ same \in BOOLEAN
    /\ differing = 0
    /\ named \in Stamps
    /\ newest = IF PickOlder THEN 1 ELSE 2
    /\ flag \in Flags

Compare ==
    /\ phase = "compare"
    /\ phase' = "done"
    /\ files' = IF WriteResult THEN files \union {"result.json"} ELSE files
    /\ differing' = IF same /\ ~ReportSame THEN 0 ELSE 1
    /\ newest' = IF ApplyFlags /\ flag # "off" THEN 1 ELSE newest
    /\ UNCHANGED <<same, named, flag>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Compare \/ Done

Spec == Init /\ [][Next]_vars

WritesNoResultFile == "result.json" \notin files
SelfReportsNoDifference == (phase = "done" /\ same) => differing = 0
NewestIsNewestStamp == newest = 2
FlagsKeepComparedRuns == newest = (IF PickOlder THEN 1 ELSE 2)
====

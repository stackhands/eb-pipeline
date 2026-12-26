---- MODULE StatusCompareTarget ----
\* Models narrowComparable and loadComparable in zig/summary.zig.
\* compareRuns calls selectedRuns before those checks, so stamp 2 stays the newest log stamp.
\* want is --target. dirN and entryN are the newest run. dirA and entryA are the named run.
\* One stamp has one target directory and one summary entry.
EXTENDS FiniteSets

CONSTANT ReplaceNewest
CONSTANT IgnoreMissingDir
CONSTANT IgnoreMissingEntry

VARIABLES phase, newest, named, want, dirN, dirA, entryN, entryA, code

vars == <<phase, newest, named, want, dirN, dirA, entryN, entryA, code>>

Stamps == {1, 2}

Init ==
    /\ phase = "compare"
    /\ newest = 2
    /\ code = 0
    /\ want \in BOOLEAN
    /\ named \in Stamps
    /\ dirN \in BOOLEAN
    /\ entryN \in BOOLEAN
    /\ dirA \in BOOLEAN
    /\ entryA \in BOOLEAN
    /\ (named = 2) => (dirA = dirN /\ entryA = entryN)

Narrow ==
    /\ phase = "compare"
    /\ phase' = "done"
    /\ newest' = IF ReplaceNewest /\ want /\ ~dirN /\ dirA THEN 1 ELSE newest
    /\ code' =
        IF ~want THEN 0
        ELSE IF (~dirN \/ ~dirA) /\ ~IgnoreMissingDir THEN 1
        ELSE IF (~entryN \/ ~entryA) /\ ~IgnoreMissingEntry THEN 1
        ELSE 0
    /\ UNCHANGED <<named, want, dirN, dirA, entryN, entryA>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Narrow \/ Done

Spec == Init /\ [][Next]_vars

TargetKeepsNewestStamp == newest = 2
MissingDirectoryExits ==
    (phase = "done" /\ want /\ (~dirN \/ ~dirA)) => code = 1
MissingEntryExits ==
    (phase = "done" /\ want /\ dirN /\ dirA /\ (~entryN \/ ~entryA)) => code = 1
====

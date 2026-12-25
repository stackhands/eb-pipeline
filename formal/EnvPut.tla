---- MODULE EnvPut ----
\* Models EnvMap.put in zig/resolve.zig for two puts.
\* A duplicate key releases the spare key copy and the replaced value.
\* The stored value is the latest one.
EXTENDS Naturals

CONSTANTS ReleaseSpare, ReleaseOld, KeepLatest, TypeBroken

VARIABLES first, second, state, phase

vars == <<first, second, state, phase>>

Keys == {"a", "b"}
Vals == {"one", "two"}
Puts == [key : Keys, val : Vals]
Holds == {"released", "held", "handed"}

PutOf(x, y) ==
    IF x.key = y.key THEN
        [spareKey |-> IF ReleaseSpare THEN "released" ELSE "held",
         replacedVal |-> IF ReleaseOld THEN "released" ELSE "held",
         keptKey |-> "handed",
         keptVal |-> "handed",
         latest |-> IF KeepLatest THEN y.val ELSE x.val,
         entries |-> 1]
    ELSE
        [spareKey |-> "handed",
         replacedVal |-> "handed",
         keptKey |-> "handed",
         keptVal |-> "handed",
         latest |-> y.val,
         entries |-> 2]

Init ==
    /\ first \in Puts
    /\ second \in Puts
    /\ state = [spareKey |-> "released", replacedVal |-> "released",
                keptKey |-> "released", keptVal |-> "released",
                latest |-> "one", entries |-> 0]
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"

Run ==
    /\ phase = "start"
    /\ state' = PutOf(first, second)
    /\ phase' = "done"
    /\ UNCHANGED <<first, second>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Run \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ first \in Puts
    /\ second \in Puts
    /\ phase \in {"start", "done"}
    /\ state.spareKey \in Holds
    /\ state.replacedVal \in Holds
    /\ state.keptKey \in Holds
    /\ state.keptVal \in Holds
    /\ state.latest \in Vals
    /\ state.entries \in 0..2

Duplicate == phase = "done" /\ first.key = second.key

DuplicateReleasesSpareKey == Duplicate => state.spareKey = "released"

DuplicateReleasesReplacedValue == Duplicate => state.replacedVal = "released"

DuplicateKeepsLatest == Duplicate => state.latest = second.val
====

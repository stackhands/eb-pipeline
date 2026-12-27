---- MODULE ElfMap ----
\* Models walk and parse in zig/elf_check.zig.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS KeepMapping, AcceptSecondInterp, AcceptSecondDynamic, RefuseSingle, TypeBroken

VARIABLES sizes, next, held, open, headers, accepted

vars == <<sizes, next, held, open, headers, accepted>>

HeaderSets == {
    <<"interp", "dynamic", "other">>,
    <<"interp", "other", "interp">>,
    <<"dynamic", "dynamic">>,
    <<"other">>
}

Count(hs, k) == Cardinality({i \in 1..Len(hs) : hs[i] = k})

Accept(hs) ==
    /\ (Count(hs, "interp") <= 1 \/ AcceptSecondInterp)
    /\ (Count(hs, "dynamic") <= 1 \/ AcceptSecondDynamic)
    /\ ~(RefuseSingle /\ Count(hs, "interp") = 1)

Init ==
    /\ sizes \in {<<a, b>> : a, b \in 0..2}
    /\ next = 1
    /\ held = 0
    /\ open = FALSE
    /\ headers \in HeaderSets
    /\ accepted = "pending"

Open ==
    /\ next <= Len(sizes)
    /\ ~open
    /\ held' = held + sizes[next]
    /\ open' = TRUE
    /\ UNCHANGED <<sizes, next, headers, accepted>>

Close ==
    /\ open
    /\ held' = IF KeepMapping THEN held ELSE 0
    /\ open' = FALSE
    /\ next' = IF TypeBroken THEN Len(sizes) + 2 ELSE next + 1
    /\ UNCHANGED <<sizes, headers, accepted>>

Decide ==
    /\ accepted = "pending"
    /\ accepted' = IF Accept(headers) THEN "yes" ELSE "no"
    /\ UNCHANGED <<sizes, next, held, open, headers>>

Done ==
    /\ next > Len(sizes)
    /\ ~open
    /\ accepted # "pending"
    /\ UNCHANGED vars

Spec == Init /\ [][Open \/ Close \/ Decide \/ Done]_vars

TypeOK ==
    /\ next \in 1..(Len(sizes) + 1)
    /\ held \in Nat
    /\ open \in BOOLEAN
    /\ accepted \in {"pending", "yes", "no"}

InspectedFilesLeaveNoMapping == ~open => held = 0

SecondInterpreterIsRefused ==
    (accepted # "pending" /\ Count(headers, "interp") > 1) => accepted = "no"

SecondDynamicIsRefused ==
    (accepted # "pending" /\ Count(headers, "dynamic") > 1) => accepted = "no"

OneOfEachHeaderIsAccepted ==
    (accepted # "pending" /\ Count(headers, "interp") = 1 /\ Count(headers, "dynamic") = 1) => accepted = "yes"
====

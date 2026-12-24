---- MODULE StatusLineCount ----
\* Models unfinishedCount, statusTextWith and statusJsonWith in zig/summary.zig.
\* statusJsonWith in zig/summary.zig uses the same count.
\* other is every package status other than success and failed.
EXTENDS Naturals, FiniteSets

CONSTANTS N, KeepSuccess, DropOther, Lie, PrintWhenHidden, PrintWhenUnreadable, SplitCounts, CountSuccessAsOpen

VARIABLES seen, textLines, jsonLines, choice, show, readable

vars == <<seen, textLines, jsonLines, choice, show, readable>>

Statuses == {"success", "failed", "other"}

IsUnfinished(status) == status # "success" \/ CountSuccessAsOpen

Init ==
    /\ seen = 0
    /\ textLines = 0
    /\ jsonLines = 0
    /\ choice \in [1..N -> Statuses]
    /\ show \in BOOLEAN
    /\ readable \in BOOLEAN

Step ==
    /\ seen < N
    /\ LET status == choice[seen + 1]
           wanted == IsUnfinished(status)
           kept == IF KeepSuccess THEN TRUE
                   ELSE IF DropOther THEN status = "failed"
                   ELSE wanted
           emit == kept /\ (
                       (show /\ readable) \/
                       (PrintWhenHidden /\ ~show /\ readable) \/
                       (PrintWhenUnreadable /\ show /\ ~readable)
                   )
           extra == IF Lie /\ wanted THEN 1 ELSE 0
           n == IF emit THEN 1 + extra ELSE 0
       IN /\ seen' = seen + 1
          /\ textLines' = textLines + n
          /\ jsonLines' = jsonLines + IF SplitCounts THEN 0 ELSE n
    /\ UNCHANGED <<choice, show, readable>>

Idle ==
    /\ seen = N
    /\ UNCHANGED vars

Next == Step \/ Idle

Spec == Init /\ [][Next]_vars

Unfinished == Cardinality({x \in 1..N : IsUnfinished(choice[x])})

Successes == Cardinality({x \in 1..N : choice[x] = "success"})

LinesMatchUnfinished ==
    (seen = N /\ show /\ readable) => textLines = Unfinished

NoLinesWithoutFlag ==
    (seen = N /\ ~show /\ readable) => textLines = 0

NoLinesWhenUnreadable ==
    (seen = N /\ ~readable) => textLines = 0

TextMatchesJson ==
    textLines = jsonLines

Partition ==
    Unfinished + Successes = N

====

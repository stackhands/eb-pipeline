---- MODULE StampType ----
\* Models listingKeeps in zig/summary.zig.
CONSTANTS TrustListedDir, KeepListedOther, StatKnown, StatUnknown, KeepFailedStat

VARIABLES listed, stated, statFailed, kept, stats

vars == <<listed, stated, statFailed, kept, stats>>

Types == {"dir", "reg", "lnk", "unknown"}

Init ==
    /\ listed \in Types
    /\ stated \in {"dir", "reg", "lnk"}
    /\ statFailed \in {TRUE, FALSE}
    /\ kept = "pending"
    /\ stats = 0

Decide ==
    /\ kept = "pending"
    /\ IF listed = "dir"
         THEN /\ kept' = IF TrustListedDir THEN "kept" ELSE "dropped"
              /\ stats' = IF StatKnown THEN 1 ELSE 0
       ELSE IF listed = "unknown"
         THEN /\ IF StatUnknown
                    THEN /\ stats' = 1
                         /\ IF statFailed
                              THEN kept' = IF KeepFailedStat THEN "kept" ELSE "dropped"
                              ELSE kept' = IF stated = "dir" THEN "kept" ELSE "dropped"
                    ELSE /\ kept' = "dropped"
                         /\ stats' = 0
       ELSE /\ kept' = IF KeepListedOther THEN "kept" ELSE "dropped"
            /\ stats' = IF StatKnown THEN 1 ELSE 0
    /\ UNCHANGED <<listed, stated, statFailed>>

Done ==
    /\ kept # "pending"
    /\ UNCHANGED vars

Next == Decide \/ Done

Spec == Init /\ [][Next]_vars

ListedDirectoryStays ==
    (listed = "dir" /\ kept # "pending") => (kept = "kept")

ListedOtherLeaves ==
    (listed \in {"reg", "lnk"} /\ kept # "pending") => (kept = "dropped")

KnownTypeIsNotStated ==
    (listed # "unknown") => (stats = 0)

UnknownUsesStat ==
    (listed = "unknown" /\ kept # "pending") =>
        ((stats = 1) /\
         (IF statFailed THEN kept = "dropped"
          ELSE (kept = "kept") = (stated = "dir")))

====

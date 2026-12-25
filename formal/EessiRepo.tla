---- MODULE EessiRepo ----
\* Models eessiRoot, eessiLmod and applyEessi in zig/module_setup.zig.
EXTENDS Naturals

CONSTANTS LmodFromInitFile, LoseType

VARIABLES decided, cvmfsRepoSet, initFileRepo, lmodRepo, modulePathRepo

vars == <<decided, cvmfsRepoSet, initFileRepo, lmodRepo, modulePathRepo>>

Root == IF cvmfsRepoSet THEN "cvmfs" ELSE "public"

Init ==
    /\ decided = FALSE
    /\ cvmfsRepoSet \in BOOLEAN
    /\ initFileRepo \in {"cvmfs", "public", "other"}
    /\ lmodRepo = "none"
    /\ modulePathRepo = "none"

Decide ==
    /\ ~decided
    /\ decided' = TRUE
    /\ lmodRepo' = IF LoseType THEN "lost" ELSE IF LmodFromInitFile THEN initFileRepo ELSE Root
    /\ modulePathRepo' = Root
    /\ UNCHANGED <<cvmfsRepoSet, initFileRepo>>

Idle ==
    /\ decided
    /\ UNCHANGED vars

Next == Decide \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ decided \in BOOLEAN
    /\ cvmfsRepoSet \in BOOLEAN
    /\ initFileRepo \in {"cvmfs", "public", "other"}
    /\ lmodRepo \in {"cvmfs", "public", "other", "none"}
    /\ modulePathRepo \in {"cvmfs", "public", "other", "none"}

SameRepository == decided => lmodRepo = modulePathRepo

LmodFromRoot == decided => lmodRepo = Root
====

---- MODULE ModulesCmd ----
\* Models modulesCmdAfter and the modulecmd loop of applySetupFile in zig/module_setup.zig.
\* candidate 1 comes before candidate 2 in the setup file, and result 0 is no modulecmd.
EXTENDS Naturals

CONSTANTS ReadComments, FirstOnly, LoseType

VARIABLES decided, result, comment1, exec1, comment2, exec2

vars == <<decided, result, comment1, exec1, comment2, exec2>>

Named(comment) == ReadComments \/ ~comment

Init ==
    /\ decided = FALSE
    /\ result = 0
    /\ comment1 \in BOOLEAN
    /\ exec1 \in BOOLEAN
    /\ comment2 \in BOOLEAN
    /\ exec2 \in BOOLEAN

Decide ==
    /\ ~decided
    /\ decided' = TRUE
    /\ result' =
        IF LoseType THEN 3
        ELSE IF Named(comment1) /\ exec1 THEN 1
        ELSE IF FirstOnly /\ Named(comment1) THEN 0
        ELSE IF Named(comment2) /\ exec2 THEN 2
        ELSE 0
    /\ UNCHANGED <<comment1, exec1, comment2, exec2>>

Idle ==
    /\ decided
    /\ UNCHANGED vars

Next == Decide \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ decided \in BOOLEAN
    /\ result \in 0..2
    /\ comment1 \in BOOLEAN
    /\ exec1 \in BOOLEAN
    /\ comment2 \in BOOLEAN
    /\ exec2 \in BOOLEAN

CommentNamesNothing ==
    decided => ((result = 1 => ~comment1) /\ (result = 2 => ~comment2))

LaterCandidateTried ==
    (decided /\ ~(~comment1 /\ exec1) /\ ~comment2 /\ exec2) => result = 2
====

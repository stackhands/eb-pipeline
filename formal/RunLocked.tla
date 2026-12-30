---- MODULE RunLocked ----
\* Models decide, identity and attestAgrees in zig/locked.zig, and the
\* order of the lock check, the gates and the phases in cmdRunInner in
\* zig/eb_pipeline.zig and run in zig/run.zig.
EXTENDS Naturals

CONSTANTS IgnoreDiff, IgnoreAttest, ExecuteEarly, WriteOnRefuse, ClockWhenLocked, DropGiven, UnlockedRefuses, TypeBroken

VARIABLES locked, same, attest, hasGivenId, hasGivenStamp, chosenId, chosenStamp, stage, executed, wrote, exit

vars == <<locked, same, attest, hasGivenId, hasGivenStamp, chosenId, chosenStamp, stage, executed, wrote, exit>>

Ids == {"none", "given", "saved", "clock"}
Stages == {"start", "planned", "accepted", "refused", "done"}

Init ==
    /\ locked \in BOOLEAN
    /\ same \in BOOLEAN
    /\ attest \in BOOLEAN
    /\ hasGivenId \in BOOLEAN
    /\ hasGivenStamp \in BOOLEAN
    /\ chosenId = "none"
    /\ chosenStamp = "none"
    /\ stage = "start"
    /\ executed = FALSE
    /\ wrote = FALSE
    /\ exit = 0

Pick(given) ==
    IF given THEN (IF DropGiven /\ locked THEN "saved" ELSE "given")
    ELSE IF locked /\ ~ClockWhenLocked THEN "saved"
    ELSE "clock"

Choose ==
    /\ stage = "start"
    /\ chosenId' = Pick(hasGivenId)
    /\ chosenStamp' = Pick(hasGivenStamp)
    /\ stage' = "planned"
    /\ UNCHANGED <<locked, same, attest, hasGivenId, hasGivenStamp, executed, wrote, exit>>

Accept ==
    IF ~locked THEN ~UnlockedRefuses
    ELSE (same \/ IgnoreDiff) /\ (attest \/ IgnoreAttest)

Lock ==
    /\ stage = "planned"
    /\ IF Accept
       THEN /\ stage' = "accepted"
            /\ executed' = ExecuteEarly
            /\ UNCHANGED <<wrote, exit>>
       ELSE /\ stage' = "refused"
            /\ executed' = ExecuteEarly
            /\ wrote' = WriteOnRefuse
            /\ exit' = IF TypeBroken THEN 1 ELSE 78
    /\ UNCHANGED <<locked, same, attest, hasGivenId, hasGivenStamp, chosenId, chosenStamp>>

Execute ==
    /\ stage = "accepted"
    /\ executed' = TRUE
    /\ wrote' = TRUE
    /\ stage' = "done"
    /\ UNCHANGED <<locked, same, attest, hasGivenId, hasGivenStamp, chosenId, chosenStamp, exit>>

Idle ==
    /\ stage \in {"done", "refused"}
    /\ UNCHANGED vars

Next == Choose \/ Lock \/ Execute \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ locked \in BOOLEAN
    /\ same \in BOOLEAN
    /\ attest \in BOOLEAN
    /\ hasGivenId \in BOOLEAN
    /\ hasGivenStamp \in BOOLEAN
    /\ chosenId \in Ids
    /\ chosenStamp \in Ids
    /\ stage \in Stages
    /\ executed \in BOOLEAN
    /\ wrote \in BOOLEAN
    /\ exit \in {0, 78}

ExecutedOnlyWhenAccepted ==
    executed => stage \in {"done"}

DifferenceIsRefused ==
    (locked /\ ~same /\ stage \in {"accepted", "refused", "done"}) => stage = "refused"

InputChangeIsRefused ==
    (locked /\ ~attest /\ stage \in {"accepted", "refused", "done"}) => stage = "refused"

RefusalWritesNothing ==
    stage = "refused" => ~wrote /\ ~executed

UnlockedIsNotRefused ==
    ~locked => stage # "refused"

AbsentIdentityIsSaved ==
    (locked /\ stage # "start") =>
        /\ (~hasGivenId => chosenId = "saved")
        /\ (~hasGivenStamp => chosenStamp = "saved")

GivenIdentityIsKept ==
    stage # "start" =>
        /\ (hasGivenId => chosenId = "given")
        /\ (hasGivenStamp => chosenStamp = "given")
====

---- MODULE IntegrationSmoke ----
\* Models run in examples/integration-smoke.zig.
EXTENDS Naturals

CONSTANTS SkipStep, InstallUnchecked, StubSkipsPublish, AcceptBadShard, ToolsReady, ReuseUnmatched

VARIABLES step, checked, matched, stub, published, shard

vars == <<step, checked, matched, stub, published, shard>>

\* step 0 download, 1 load EESSI, 2 guard, 3 prepare, 4 stamp,
\* 5 failed, 6 rotate, 7 staged, 8 plan, 9 cvmfs, 10 done, 11 refused.
\* The no-mount path downloads before apptainer exec.
\* ToolsReady reuses that download and still enters load.
\* ReuseUnmatched records the reuse without the checksum match.

Init ==
    /\ step = 0
    /\ checked = FALSE
    /\ matched = FALSE
    /\ stub = 0
    /\ published = FALSE
    /\ shard = 99

CheckSum ==
    /\ step = 0
    /\ ~checked
    /\ checked' = TRUE
    /\ matched' \in BOOLEAN
    /\ UNCHANGED <<step, stub, published, shard>>

Install ==
    /\ step = 0
    /\ (checked /\ matched) \/ InstallUnchecked
    /\ step' = 1
    /\ UNCHANGED <<checked, matched, stub, published, shard>>

\* The inner run reuses the host download and enters load with that checksum match.
Reuse ==
    /\ ToolsReady
    /\ step = 0
    /\ ~checked
    /\ checked' = TRUE
    /\ matched' = ~ReuseUnmatched
    /\ step' = 1
    /\ UNCHANGED <<stub, published, shard>>

Advance ==
    /\ step \in 1..7
    /\ step' = IF SkipStep /\ step = 4 THEN 6 ELSE step + 1
    /\ UNCHANGED <<checked, matched, stub, published, shard>>

PlanShard ==
    /\ step = 8
    /\ shard' \in IF AcceptBadShard THEN {0, 1, 3} ELSE {0, 3}
    /\ step' = 9
    /\ UNCHANGED <<checked, matched, stub, published>>

StubList ==
    /\ step = 9
    /\ stub = 0
    /\ stub' = 1
    /\ UNCHANGED <<step, checked, matched, published, shard>>

StubTransaction ==
    /\ step = 9
    /\ stub = 1
    /\ stub' = 2
    /\ UNCHANGED <<step, checked, matched, published, shard>>

StubSync ==
    /\ step = 9
    /\ stub = 2
    /\ stub' = IF StubSkipsPublish THEN 4 ELSE 3
    /\ UNCHANGED <<step, checked, matched, published, shard>>

StubPublish ==
    /\ step = 9
    /\ stub = 3
    /\ stub' = 4
    /\ published' = TRUE
    /\ UNCHANGED <<step, checked, matched, shard>>

Finish ==
    /\ step = 9
    /\ stub = 4
    /\ step' = 10
    /\ UNCHANGED <<checked, matched, stub, published, shard>>

Refuse ==
    /\ step = 0
    /\ checked
    /\ ~matched
    /\ step' = 11
    /\ UNCHANGED <<checked, matched, stub, published, shard>>

Idle ==
    /\ step \in {10, 11}
    /\ UNCHANGED vars

Next ==
    \/ CheckSum
    \/ Install
    \/ Reuse
    \/ Advance
    \/ PlanShard
    \/ StubList
    \/ StubTransaction
    \/ StubSync
    \/ StubPublish
    \/ Finish
    \/ Refuse
    \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ step \in 0..11
    /\ checked \in BOOLEAN
    /\ matched \in BOOLEAN
    /\ stub \in 0..4
    /\ published \in BOOLEAN
    /\ shard \in {0, 1, 3, 99}

StepsInOrder ==
    [][step' >= step /\ (step' =< step + 1 \/ step' = 11)]_vars

InstallNeedsChecksum ==
    (step \in 1..10) => (checked /\ matched)

ShardAccepted ==
    (step \in 9..10) => shard \in {0, 3}

StubPublishes ==
    step = 10 => published
====

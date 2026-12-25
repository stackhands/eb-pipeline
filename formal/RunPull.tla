---- MODULE RunPull ----
\* Models pullUnit in zig/eb_pipeline.zig, unreportedPull in zig/run.zig,
\* admittedFootprint in zig/plan.zig, and workerName, maskCores,
\* affinityCores, allocationCores and allocationMem in zig/fill.zig.
EXTENDS Integers, Sequences, FiniteSets
CONSTANTS
  PullWithoutPlan, PullMixed, KeepUnits, DropUnits,
  SkipReported, FinalizeUnreported, ElsewhereOnFailure,
  SlurmOverridesCores, IgnoreSlurmCores, IgnoreSlurmMem, SlurmOverridesMem,
  ZeroAbsentCores, UnboundSeen, SlurmOverridesZeroMem,
  AcceptRewrittenId, MaxFootprint, OverflowMask

VARIABLES pull, shardPlan, mixed, decision, reported, agentOk, line,
          givenCores, slurmCores, seenCores, cores,
          hasGivenMem, givenMem, slurmMem, mem

vars == <<pull, shardPlan, mixed, decision, reported, agentOk, line,
          givenCores, slurmCores, seenCores, cores,
          hasGivenMem, givenMem, slurmMem, mem>>

\* Stand-in for 4294967295, the largest u32. TLC stores integers through 2^31 - 1.
CoreLimit == 8

\* An absent memory. An explicit memory of 0 stays 0.
Absent == -1

\* A footprint the shard plan does not give.
MissingFoot == -1

Alnum == {
  "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
  "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
  "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
  "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
  "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"}

Plain == Alnum \cup {".", "_", "-"}

StemOf(id) == [i \in 1..Len(id) |-> IF id[i] \in Plain THEN id[i] ELSE "_"]

PrefixN(stemmed) ==
  [i \in 1..(Len(stemmed) + 1) |-> IF i = 1 THEN "n" ELSE stemmed[i - 1]]

Named(stemmed) ==
  IF Len(stemmed) = 0 THEN <<"n">>
  ELSE IF stemmed[1] \in Alnum THEN stemmed
  ELSE PrefixN(stemmed)

TakePrefix(seq, n) ==
  IF Len(seq) > n THEN SubSeq(seq, 1, n) ELSE seq

WorkerName(id) == TakePrefix(Named(StemOf(id)), 64)

\* TLC does not apply a string as a function, so a run id is a sequence of characters.
Same(a, b) ==
  /\ Len(a) = Len(b)
  /\ \A i \in 1..Len(a) : a[i] = b[i]

PullOf(id) ==
  IF ~Same(WorkerName(id), id) /\ ~AcceptRewrittenId THEN "refused" ELSE "agent"

Long65 == [i \in 1..65 |-> "a"]
Long64 == [i \in 1..64 |-> "a"]
PlusId == <<"p", "r", "-", "1", "2", "3", "4", ".", "r", "o", "m", "e", "+", "g", "p", "u">>
ColonId == <<"p", "r", "-", "1", "2", "3", "4", ".", "r", "o", "m", "e", ":", "g", "p", "u">>
AtId == <<"p", "r", "-", "1", "2", "3", "4", ".", "r", "o", "m", "e", "@", "g", "p", "u">>
UnderId == <<"p", "r", "-", "1", "2", "3", "4", ".", "r", "o", "m", "e", "_", "g", "p", "u">>
RunSlash == <<"r", "u", "n", "/", "7", "-", "c", "p", "u">>
RunPlain == <<"r", "u", "n", "_", "7", "-", "c", "p", "u">>
SlashX == <<"/", "x">>
NSlashX == <<"n", "_", "x">>

PresentSum(a, b) ==
  IF a = MissingFoot /\ b = MissingFoot THEN MissingFoot
  ELSE IF MaxFootprint THEN
    IF a = MissingFoot THEN b
    ELSE IF b = MissingFoot THEN a
    ELSE IF a > b THEN a ELSE b
  ELSE (IF a = MissingFoot THEN 0 ELSE a) + (IF b = MissingFoot THEN 0 ELSE b)

MissingCount(a, b) ==
  IF MaxFootprint THEN 0
  ELSE (IF a = MissingFoot THEN 1 ELSE 0) + (IF b = MissingFoot THEN 1 ELSE 0)

Admitted(a, b, d) ==
  LET f == PresentSum(a, b)
      m == MissingCount(a, b)
  IN IF f = MissingFoot /\ m = 0 THEN d
     ELSE (IF f = MissingFoot THEN 0 ELSE f) + (d * m)

AdmittedBare(d) == d

\* TLC stores integers through 2^31 - 1, so a 64-bit affinity word is not a model value.
\* maskCores counts set bits. A full mask is the 1024 indices 0..1023.
\* OverflowMask is the 10-bit CPU_COUNT overflow, which turns 1024 into 0.
MaskCount(bits) ==
  LET n == Cardinality(bits)
  IN IF OverflowMask /\ n > 1023 THEN 0 ELSE n

ReadAffinity(ok, bits) == IF ok THEN MaskCount(bits) ELSE 1

Init ==
  /\ pull \in BOOLEAN
  /\ shardPlan \in BOOLEAN
  /\ mixed \in BOOLEAN
  /\ decision = "pending"
  /\ reported \in BOOLEAN
  /\ agentOk \in BOOLEAN
  /\ line = "pending"
  /\ givenCores \in {0, 6}
  /\ slurmCores \in {0, 12}
  /\ seenCores \in {0, 4, 9}
  /\ cores = 0
  /\ hasGivenMem \in BOOLEAN
  /\ givenMem \in {0, 900}
  /\ slurmMem \in {0, 2048}
  /\ mem = Absent

BoundedSeen ==
  LET floored == IF seenCores < 1 THEN 1 ELSE seenCores IN
  IF floored > CoreLimit /\ ~UnboundSeen THEN CoreLimit ELSE floored

Decide ==
  /\ decision = "pending"
  /\ decision' =
       IF ~pull
         THEN IF DropUnits THEN "agent" ELSE "units"
         ELSE IF ~shardPlan
           THEN IF PullWithoutPlan THEN "agent" ELSE "refused"
           ELSE IF mixed
             THEN IF PullMixed THEN "agent" ELSE "refused"
             ELSE IF KeepUnits THEN "units" ELSE "agent"
  /\ line' =
       IF reported
         THEN IF SkipReported THEN "elsewhere" ELSE "finalized"
         ELSE IF agentOk
           THEN IF FinalizeUnreported THEN "finalized" ELSE "elsewhere"
           ELSE IF ElsewhereOnFailure THEN "elsewhere" ELSE "agentFailed"
  /\ cores' =
       IF givenCores > 0
         THEN IF SlurmOverridesCores /\ slurmCores > 0 THEN slurmCores ELSE givenCores
         ELSE IF slurmCores > 0 /\ ~IgnoreSlurmCores THEN slurmCores
         ELSE IF ZeroAbsentCores THEN 0 ELSE BoundedSeen
  /\ mem' =
       IF hasGivenMem
         THEN IF givenMem > 0
                THEN IF SlurmOverridesMem /\ slurmMem > 0 THEN slurmMem ELSE givenMem
                ELSE IF SlurmOverridesZeroMem /\ slurmMem > 0 THEN slurmMem ELSE givenMem
         ELSE IF slurmMem > 0 /\ ~IgnoreSlurmMem THEN slurmMem ELSE Absent
  /\ UNCHANGED <<pull, shardPlan, mixed, reported, agentOk, givenCores, slurmCores, seenCores, hasGivenMem, givenMem, slurmMem>>

Done ==
  /\ decision # "pending"
  /\ UNCHANGED vars

Next == Decide \/ Done

Spec == Init /\ [][Next]_vars

PullNeedsShardPlan ==
  (decision # "pending" /\ pull /\ ~shardPlan) => decision = "refused"

CpuPrerequisitesRefused ==
  (decision # "pending" /\ pull /\ shardPlan /\ mixed) => decision = "refused"

OneKindOfNodeIsPulled ==
  (decision # "pending" /\ pull /\ shardPlan /\ ~mixed) => decision = "agent"

WithoutPullUnitsStay ==
  (decision # "pending" /\ ~pull) => decision = "units"

ReportedLineIsFinalized ==
  (line # "pending" /\ reported) => line = "finalized"

UnreportedCleanAgentIsElsewhere ==
  (line # "pending" /\ ~reported /\ agentOk) => line = "elsewhere"

UnreportedFailedAgentNamesAgent ==
  (line # "pending" /\ ~reported /\ ~agentOk) => line = "agentFailed"

GivenCoresAreKept ==
  (decision # "pending" /\ givenCores > 0) => cores = givenCores

SlurmCoresFillAbsentCores ==
  (decision # "pending" /\ givenCores = 0 /\ slurmCores > 0) => cores = slurmCores

SlurmMemoryFillsAbsentMemory ==
  (decision # "pending" /\ ~hasGivenMem /\ slurmMem > 0) => mem = slurmMem

GivenMemoryIsKept ==
  (decision # "pending" /\ hasGivenMem /\ givenMem > 0) => mem = givenMem

AbsentCoresAtLeastOne ==
  (decision # "pending" /\ givenCores = 0 /\ slurmCores = 0) => cores >= 1

AbsentCoresFitLimit ==
  (decision # "pending" /\ givenCores = 0 /\ slurmCores = 0) => cores =< CoreLimit

ExplicitZeroMemoryIsKept ==
  (decision # "pending" /\ hasGivenMem /\ givenMem = 0) => mem = 0

RewrittenRunIdIsRefused ==
  (decision # "pending") =>
    /\ PullOf(PlusId) = "refused"
    /\ PullOf(ColonId) = "refused"
    /\ PullOf(AtId) = "refused"
    /\ PullOf(Long65) = "refused"
    /\ PullOf(UnderId) = "agent"
    /\ PullOf(Long64) = "agent"
    /\ PullOf(RunSlash) = "refused"
    /\ Same(WorkerName(PlusId), UnderId)
    /\ Same(WorkerName(ColonId), UnderId)
    /\ Same(WorkerName(AtId), UnderId)
    /\ Same(WorkerName(Long65), Long64)
    /\ Same(WorkerName(RunSlash), RunPlain)
    /\ Same(WorkerName(SlashX), NSlashX)
    /\ Same(WorkerName(UnderId), UnderId)
    /\ Same(WorkerName(Long64), Long64)
    /\ ~Same(WorkerName(PlusId), PlusId)
    /\ ~Same(WorkerName(ColonId), ColonId)
    /\ ~Same(WorkerName(AtId), AtId)
    /\ ~Same(WorkerName(Long65), Long65)

PulledFootprintIsTheSum ==
  (decision # "pending") =>
    /\ Admitted(111, 222, 10) = 333
    /\ Admitted(111, MissingFoot, 10) = 121
    /\ Admitted(MissingFoot, MissingFoot, 10) = 20
    /\ Admitted(1, 2, 10) = 3
    /\ Admitted(1, 3, 10) = 4
    /\ Admitted(2, 1, 10) = 3
    /\ Admitted(2, 3, 10) = 5
    /\ AdmittedBare(10) = 10

FullAffinityMaskIsCounted ==
  (decision # "pending") =>
    /\ ReadAffinity(TRUE, 0..1023) = 1024
    /\ ReadAffinity(TRUE, (0..1023) \ {0}) = 1023
    /\ ReadAffinity(FALSE, 0..1023) = 1
    /\ MaskCount({0, 1}) = 2
    /\ MaskCount({}) = 0
====

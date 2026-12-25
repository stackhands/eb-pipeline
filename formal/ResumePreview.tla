---- MODULE ResumePreview ----
\* Models cmdRunInner in zig/eb_pipeline.zig and the resume preview branch of run in zig/run.zig,
\* including its admission job-id preflight and its out-of-memory preflight.
\* Scope.logDir in zig/resolve.zig and Planner.shardDir in zig/plan.zig select the directories.
\* Planner.shardDir writes a preview shard plan under the reserved parent .resume-preview.
\* freshDry is --dry-run without --resume-result.
\* preview is --dry-run with --resume-result while [resume] enabled is true.
\* live is --resume-result without --dry-run while [resume] enabled is true.
\* blocked is --resume-result while [resume] enabled is false.
\* writeBlock is the result, metrics, and summary write in cmdRunInner.
\* That write runs only when the run is not a dry run.
\* writeSummary records summary.json in the run directory inside that write.
\* The result file, the metrics file, and the --summary file follow their options.
\* exit "refused" is 78, exit "usage" is 2, and exit "ok" is 0.
\* shardDir is the path string Planner.shardDir returns for run id "r1".
\* LiveShardOf("r1-resume-preview") is the live path string of the run id "r1-resume-preview".
\* The model compares those strings and does not resolve a symbolic link.

EXTENDS Naturals, Sequences

CONSTANTS
    PreviewBuilds, PreviewFetches, PreviewWrites, PreviewSkipsIdentity,
    PreviewSharesLog, PreviewSharesShard, PreviewSkipsShard, PreviewSkipsPrior,
    PreviewOmitsWords, LiveSharesPreview, LiveSharesShard, FreshDryBuilds,
    MismatchContinues, BlockedRuns, PreviewRunsOom, PreviewRequiresJob, PreviewCollides

VARIABLES
    phase, mode, identity, built, fetched, prior, shard, words,
    writeBlock, exit, logDir, shardDir, identityMatch, planner,
    oom, jobGate

vars == <<phase, mode, identity, built, fetched, prior, shard, words,
          writeBlock, exit, logDir, shardDir, identityMatch, planner,
          oom, jobGate>>

LogOf(m, sharePreview, shareOther) ==
    IF m = "preview"
    THEN IF sharePreview THEN "run" ELSE "preview"
    ELSE IF shareOther THEN "preview" ELSE "run"

LiveShardOf(runId) == runId

PreviewShardOf(runId) ==
    IF PreviewCollides
    THEN runId \o "-resume-preview"
    ELSE ".resume-preview/" \o runId \o "-resume-preview"

ShardOf(m) ==
    IF m = "preview"
    THEN IF PreviewSharesShard THEN LiveShardOf("r1") ELSE PreviewShardOf("r1")
    ELSE IF LiveSharesShard THEN PreviewShardOf("r1") ELSE LiveShardOf("r1")

Init ==
    /\ phase = "start"
    /\ mode \in {"freshDry", "preview", "live", "blocked"}
    /\ identity = FALSE
    /\ built = FALSE
    /\ fetched = FALSE
    /\ prior = FALSE
    /\ shard = FALSE
    /\ words = FALSE
    /\ writeBlock = FALSE
    /\ exit = "none"
    /\ logDir = "none"
    /\ shardDir = "none"
    /\ oom = FALSE
    /\ jobGate = FALSE
    /\ \/ /\ mode \in {"preview", "live"}
          /\ identityMatch \in BOOLEAN
          /\ planner \in BOOLEAN
       \/ /\ mode \in {"freshDry", "blocked"}
          /\ identityMatch = TRUE
          /\ planner = FALSE

Blocked ==
    /\ phase = "start"
    /\ mode = "blocked"
    /\ IF BlockedRuns
       THEN /\ phase' = "done"
            /\ exit' = "ok"
            /\ prior' = TRUE
            /\ identity' = TRUE
            /\ words' = TRUE
            /\ writeBlock' = TRUE
            /\ logDir' = "preview"
            /\ shardDir' = PreviewShardOf("r1")
       ELSE /\ phase' = "usage"
            /\ exit' = "usage"
            /\ UNCHANGED <<prior, identity, words, writeBlock, logDir, shardDir>>
    /\ UNCHANGED <<mode, built, fetched, shard, identityMatch, planner, oom, jobGate>>

Open ==
    /\ phase = "start"
    /\ mode \in {"preview", "live"}
    /\ phase' = "opened"
    /\ prior' = ~PreviewSkipsPrior
    /\ logDir' = LogOf(mode, PreviewSharesLog, LiveSharesPreview)
    /\ shardDir' = ShardOf(mode)
    /\ oom' = (mode = "live" \/ PreviewRunsOom)
    /\ jobGate' = (mode = "live" \/ PreviewRequiresJob)
    /\ UNCHANGED <<mode, identity, built, fetched, shard, words, writeBlock, exit, identityMatch, planner>>

ChooseFresh ==
    /\ phase = "start"
    /\ mode = "freshDry"
    /\ phase' = "opened"
    /\ logDir' = LogOf(mode, PreviewSharesLog, LiveSharesPreview)
    /\ shardDir' = ShardOf(mode)
    /\ UNCHANGED <<mode, identity, built, fetched, prior, shard, words, writeBlock, exit, identityMatch, planner, oom, jobGate>>

Identity ==
    /\ phase = "opened"
    /\ mode \in {"preview", "live"}
    /\ ~(mode = "preview" /\ PreviewSkipsIdentity)
    /\ phase' = "identified"
    /\ identity' = TRUE
    /\ UNCHANGED <<mode, built, fetched, prior, shard, words, writeBlock, exit, logDir, shardDir, identityMatch, planner, oom, jobGate>>

SkipIdentity ==
    /\ phase = "opened"
    /\ mode = "preview"
    /\ PreviewSkipsIdentity
    /\ phase' = "identified"
    /\ UNCHANGED <<mode, identity, built, fetched, prior, shard, words, writeBlock, exit, logDir, shardDir, identityMatch, planner, oom, jobGate>>

FreshDry ==
    /\ phase = "opened"
    /\ mode = "freshDry"
    /\ phase' = IF FreshDryBuilds THEN "sources" ELSE "done"
    /\ fetched' = FreshDryBuilds
    /\ exit' = IF FreshDryBuilds THEN "none" ELSE "ok"
    /\ UNCHANGED <<mode, identity, built, prior, shard, words, writeBlock, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Mismatch ==
    /\ phase = "identified"
    /\ mode \in {"preview", "live"}
    /\ identityMatch = FALSE
    /\ ~MismatchContinues
    /\ phase' = "done"
    /\ exit' = "refused"
    /\ words' = FALSE
    /\ writeBlock' = (mode = "live")
    /\ UNCHANGED <<mode, identity, built, fetched, prior, shard, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Shard ==
    /\ phase = "identified"
    /\ mode \in {"preview", "live"}
    /\ (identityMatch \/ MismatchContinues)
    /\ ~(mode = "preview" /\ identityMatch /\ PreviewSkipsShard)
    /\ phase' = "planned"
    /\ shard' = planner
    /\ UNCHANGED <<mode, identity, built, fetched, prior, words, writeBlock, exit, logDir, shardDir, identityMatch, planner, oom, jobGate>>

SkipShard ==
    /\ phase = "identified"
    /\ mode = "preview"
    /\ identityMatch = TRUE
    /\ PreviewSkipsShard
    /\ phase' = "planned"
    /\ shard' = FALSE
    /\ UNCHANGED <<mode, identity, built, fetched, prior, words, writeBlock, exit, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Preview ==
    /\ phase = "planned"
    /\ mode = "preview"
    /\ words' = ~PreviewOmitsWords
    /\ writeBlock' = PreviewWrites
    /\ IF PreviewBuilds
       THEN /\ phase' = "sources"
            /\ fetched' = TRUE
            /\ exit' = exit
       ELSE IF PreviewFetches
            THEN /\ phase' = "done"
                 /\ fetched' = TRUE
                 /\ exit' = "ok"
            ELSE /\ phase' = "done"
                 /\ fetched' = FALSE
                 /\ exit' = "ok"
    /\ UNCHANGED <<mode, identity, built, prior, shard, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Sources ==
    /\ phase = "planned"
    /\ mode = "live"
    /\ phase' = "sources"
    /\ fetched' = TRUE
    /\ UNCHANGED <<mode, identity, built, prior, shard, words, writeBlock, exit, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Build ==
    /\ phase = "sources"
    /\ phase' = "done"
    /\ built' = TRUE
    /\ exit' = "ok"
    /\ writeBlock' = IF mode = "preview" THEN writeBlock ELSE TRUE
    /\ UNCHANGED <<mode, identity, fetched, prior, shard, words, logDir, shardDir, identityMatch, planner, oom, jobGate>>

Idle ==
    /\ phase \in {"done", "usage"}
    /\ UNCHANGED vars

Next ==
    \/ Blocked
    \/ Open
    \/ ChooseFresh
    \/ Identity
    \/ SkipIdentity
    \/ FreshDry
    \/ Mismatch
    \/ Shard
    \/ SkipShard
    \/ Preview
    \/ Sources
    \/ Build
    \/ Idle

Spec == Init /\ [][Next]_vars

PreviewStartsNoBuild ==
    mode = "preview" => built = FALSE

PreviewRunsIdentity ==
    (mode = "preview" /\ phase \in {"identified", "planned", "sources", "done"}) => identity = TRUE

PreviewLogIsSeparate ==
    (mode = "preview" /\ phase # "start") => logDir = "preview"

LiveLogStays ==
    (mode \in {"freshDry", "live"} /\ phase # "start") => logDir = "run"

FreshDryStartsNothing ==
    mode = "freshDry" =>
        /\ identity = FALSE
        /\ built = FALSE
        /\ fetched = FALSE
        /\ prior = FALSE
        /\ words = FALSE
        /\ writeBlock = FALSE

PreviewStartsNoFetch ==
    mode = "preview" => /\ fetched = FALSE
                        /\ phase # "sources"

PreviewWritesNothing ==
    mode = "preview" => writeBlock = FALSE

PreviewShardIsSeparate ==
    (mode = "preview" /\ phase # "start") => shardDir = ".resume-preview/r1-resume-preview"

LiveShardStays ==
    (mode \in {"freshDry", "live"} /\ phase # "start") => shardDir = "r1"

PreviewShardAvoidsSuffixedRun ==
    (mode = "preview" /\ phase # "start") => shardDir # LiveShardOf("r1-resume-preview")

PreviewStartsNoOom ==
    mode = "preview" => oom = FALSE

PreviewSkipsJobGate ==
    mode = "preview" => jobGate = FALSE

MismatchStops ==
    (mode \in {"preview", "live"} /\ identityMatch = FALSE /\ phase \in {"planned", "sources", "done"}) =>
        /\ phase = "done"
        /\ exit = "refused"
        /\ built = FALSE
        /\ fetched = FALSE
        /\ words = FALSE
        /\ identity = TRUE
        /\ shard = FALSE
        /\ writeBlock = (mode = "live")

PreviewMatchPrints ==
    (mode = "preview" /\ identityMatch /\ phase = "done" /\ ~PreviewBuilds) => words = TRUE

PreviewMatchRunsPlanner ==
    (mode = "preview" /\ identityMatch /\ planner /\ phase \in {"planned", "sources", "done"}) =>
        shard = TRUE

ResumeDisabledStops ==
    mode = "blocked" =>
        /\ identity = FALSE
        /\ built = FALSE
        /\ fetched = FALSE
        /\ words = FALSE
        /\ writeBlock = FALSE
        /\ prior = FALSE
        /\ phase \in {"start", "usage"}
        /\ (phase = "usage" => exit = "usage")

ResumeReadsPrior ==
    (mode \in {"preview", "live"} /\ phase # "start") => prior = TRUE
====

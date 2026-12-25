---- MODULE ResumePreviewCount ----
\* Models the resume preview line loop in run in zig/run.zig and previewWord in zig/resume.zig.
\* Print counts one action per unit.
\* A newline inside a unit name is outside this model.
EXTENDS Naturals, FiniteSets

CONSTANTS N, DoubleSkip, LieAboutSkip

VARIABLES seen, skips, rebuilds, choice

vars == <<seen, skips, rebuilds, choice>>

Init ==
    /\ seen = 0
    /\ skips = 0
    /\ rebuilds = 0
    /\ choice \in [1..N -> {"skip", "rebuild"}]

Print ==
    /\ seen < N
    /\ seen' = seen + 1
    /\ LET word == choice[seen + 1]
           added == IF DoubleSkip /\ word = "skip" THEN 2 ELSE 1
       IN IF word = "skip"
          THEN /\ skips' = skips + added
               /\ UNCHANGED rebuilds
          ELSE /\ rebuilds' = rebuilds + 1
               /\ UNCHANGED skips
    /\ UNCHANGED choice

Lie ==
    /\ LieAboutSkip
    /\ seen = N
    /\ skips # N
    /\ skips' = N
    /\ rebuilds' = 0
    /\ UNCHANGED <<seen, choice>>

Idle ==
    /\ seen = N
    /\ UNCHANGED vars

Next == Print \/ Lie \/ Idle

Spec == Init /\ [][Next]_vars

LinesMatchUnits ==
    skips + rebuilds = seen

FinishedAgrees ==
    seen = N =>
        /\ skips = Cardinality({x \in 1..N : choice[x] = "skip"})
        /\ rebuilds = Cardinality({x \in 1..N : choice[x] = "rebuild"})
====

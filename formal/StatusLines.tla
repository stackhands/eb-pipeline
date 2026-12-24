---- MODULE StatusLines ----
\* Models statusTextWith and statusJsonWith in zig/summary.zig.
\* cmdStatus in zig/eb_pipeline.zig passes --lines to both.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS KeepSuccess, DropUnfinished, ListUnreadable, SkipRunLine, TargetAfterLine, ForceLines, SplitJson

VARIABLES phase, readable, lines, index, sawRun, sawTarget, unfinishedListed, successListed, docs

vars == <<phase, readable, lines, index, sawRun, sawTarget, unfinishedListed, successListed, docs>>

Pkgs == <<"failed", "success", "pending">>

UnfinishedCount == Cardinality({i \in 1..Len(Pkgs) : Pkgs[i] # "success"})

Init ==
    /\ phase = "run"
    /\ readable \in {TRUE, FALSE}
    /\ lines \in {TRUE, FALSE}
    /\ index = 1
    /\ sawRun = FALSE
    /\ sawTarget = FALSE
    /\ unfinishedListed = 0
    /\ successListed = FALSE
    /\ docs = 0

Close ==
    IF SplitJson /\ lines THEN 2 ELSE 1

Unreadable ==
    /\ phase = "run"
    /\ ~readable
    /\ phase' = IF ListUnreadable THEN "pkg" ELSE "done"
    /\ docs' = IF ListUnreadable THEN docs ELSE Close
    /\ UNCHANGED <<readable, lines, index, sawRun, sawTarget, unfinishedListed, successListed>>

RunLine ==
    /\ phase = "run"
    /\ readable
    /\ ~SkipRunLine
    /\ phase' = "target"
    /\ sawRun' = TRUE
    /\ UNCHANGED <<readable, lines, index, sawTarget, unfinishedListed, successListed, docs>>

SkipRun ==
    /\ phase = "run"
    /\ readable
    /\ SkipRunLine
    /\ phase' = "target"
    /\ sawRun' = FALSE
    /\ UNCHANGED <<readable, lines, index, sawTarget, unfinishedListed, successListed, docs>>

TargetLine ==
    /\ phase = "target"
    /\ ~TargetAfterLine
    /\ phase' = "pkg"
    /\ sawTarget' = TRUE
    /\ UNCHANGED <<readable, lines, index, sawRun, unfinishedListed, successListed, docs>>

EarlyLine ==
    /\ phase = "target"
    /\ TargetAfterLine
    /\ phase' = "pkg"
    /\ sawTarget' = FALSE
    /\ UNCHANGED <<readable, lines, index, sawRun, unfinishedListed, successListed, docs>>

Package ==
    /\ phase = "pkg"
    /\ index <= Len(Pkgs)
    /\ LET status == Pkgs[index]
           requested == lines \/ ForceLines
           showUnfinished == requested /\ (status # "success") /\ ~DropUnfinished
           showSuccess == requested /\ (status = "success") /\ KeepSuccess
       IN /\ index' = index + 1
          /\ unfinishedListed' = IF showUnfinished THEN unfinishedListed + 1 ELSE unfinishedListed
          /\ successListed' = (successListed \/ showSuccess)
          /\ UNCHANGED <<phase, readable, lines, sawRun, sawTarget, docs>>

PackagesDone ==
    /\ phase = "pkg"
    /\ index > Len(Pkgs)
    /\ phase' = "done"
    /\ docs' = Close
    /\ UNCHANGED <<readable, lines, index, sawRun, sawTarget, unfinishedListed, successListed>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Unreadable \/ RunLine \/ SkipRun \/ TargetLine \/ EarlyLine \/ Package \/ PackagesDone \/ Done

Spec == Init /\ [][Next]_vars

SuccessIsOmitted == ~successListed

UnfinishedIsListed ==
    (phase = "done" /\ readable /\ lines) => (unfinishedListed = UnfinishedCount)

UnreadableHasNoLines ==
    (phase = "done" /\ ~readable) => (unfinishedListed = 0 /\ ~successListed)

RunBeforeTarget == sawTarget => sawRun

TargetBeforeLines ==
    (readable /\ (unfinishedListed > 0 \/ successListed)) => sawTarget

PlainOmitsLines ==
    (phase = "done" /\ ~lines) => (unfinishedListed = 0 /\ ~successListed)

JsonStaysDocument ==
    (phase = "done") => (docs = 1)

====

---- MODULE IntegrationSmokeInputs ----
\* Models machine, machineOf and makeWork in examples/integration-smoke.zig.
EXTENDS Naturals, Sequences

CONSTANTS DangleStack, IgnoreUnameFailure, KeepRelativeWork

VARIABLES phase, unameOk, unameName, stack, arena, machine, work, cwd, given

vars == <<phase, unameOk, unameName, stack, arena, machine, work, cwd, given>>

Archs == {"x86_64", "aarch64", "arm64", "riscv64"}

MachineOf(m) ==
    IF m \in {"x86_64", "aarch64"} THEN m
    ELSE IF m = "arm64" THEN "aarch64"
    ELSE "none"

\* A path is a sequence of components, and an absolute path starts with "/".
Absolute(p) == Len(p) > 0 /\ p[1] = "/"

Join(c, w) == c \o w

WorkDir(c, w) == IF Absolute(w) THEN w ELSE Join(c, w)

Cwds == {<<"/">>, <<"/", "srv", "smoke">>}
Givens == {<<"work">>, <<"tmp", "integration-smoke.abc">>, <<"/", "data", "work">>}

Init ==
    /\ phase = "start"
    /\ unameOk \in BOOLEAN
    /\ unameName \in Archs
    /\ stack = "unset"
    /\ arena = "unset"
    /\ machine = "unset"
    /\ work = <<>>
    /\ cwd \in Cwds
    /\ given \in Givens

MakeWork ==
    /\ phase = "start"
    /\ work' = IF KeepRelativeWork THEN given ELSE WorkDir(cwd, given)
    /\ phase' = "work"
    /\ UNCHANGED <<unameOk, unameName, stack, arena, machine, cwd, given>>

Machine ==
    /\ phase = "work"
    /\ IF ~unameOk /\ ~IgnoreUnameFailure
       THEN /\ phase' = "failed"
            /\ UNCHANGED <<stack, arena, machine>>
       ELSE IF MachineOf(unameName) = "none"
       THEN /\ phase' = "failed"
            /\ stack' = unameName
            /\ UNCHANGED <<arena, machine>>
       ELSE /\ stack' = unameName
            /\ arena' = MachineOf(unameName)
            /\ machine' = IF DangleStack THEN "stack" ELSE "arena"
            /\ phase' = "returned"
    /\ UNCHANGED <<unameOk, unameName, work, cwd, given>>

ReuseStack ==
    /\ phase = "returned"
    /\ stack' = "reused"
    /\ phase' = "after"
    /\ UNCHANGED <<unameOk, unameName, arena, machine, work, cwd, given>>

Idle ==
    /\ phase \in {"failed", "after"}
    /\ UNCHANGED vars

Next == MakeWork \/ Machine \/ ReuseStack \/ Idle

Spec == Init /\ [][Next]_vars

Seen == IF machine = "stack" THEN stack ELSE arena

TypeOK ==
    /\ phase \in {"start", "work", "returned", "after", "failed"}
    /\ unameOk \in BOOLEAN
    /\ unameName \in Archs
    /\ cwd \in Cwds
    /\ given \in Givens

MachineIsAccepted ==
    phase = "after" => Seen = MachineOf(unameName)

FailedUnameFails ==
    (~unameOk /\ phase \in {"returned", "after"}) => FALSE

WorkIsAbsolute ==
    phase # "start" => Absolute(work)

RelativeWorkIsResolved ==
    (phase # "start" /\ ~Absolute(given)) => work = Join(cwd, given)

AbsoluteWorkStays ==
    (phase # "start" /\ Absolute(given)) => work = given
====

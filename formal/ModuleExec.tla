---- MODULE ModuleExec ----
\* Models runModuleExec in zig/native_exec.zig and locate in zig/module_setup.zig.
EXTENDS Naturals

CONSTANTS ShellOnLocate, ExecAfterFailedLoad, SkipSetup, SkipUse, RefuseExecutes, LoseType

VARIABLES phase, source, shell, loaded, executed, applier

vars == <<phase, source, shell, loaded, executed, applier>>

\* phase 0 locate, 1 purge, 2 use, 3 load, 4 exec, 5 stop.
\* source 0 none, 1 setup, 2 lmod, 3 refused.
\* applier is "none", "python", or "shell".
Init ==
    /\ phase = 0
    /\ source = 0
    /\ shell = FALSE
    /\ loaded = FALSE
    /\ executed = FALSE
    /\ applier = "none"

LocateFound ==
    /\ phase = 0
    /\ source' = (IF SkipSetup THEN 2 ELSE 1)
    /\ phase' = 1
    /\ shell' = ShellOnLocate
    /\ applier' = IF ShellOnLocate THEN "shell" ELSE "python"
    /\ UNCHANGED <<loaded, executed>>

LocateMissed ==
    /\ phase = 0
    /\ source' = 3
    /\ phase' = 5
    /\ shell' = FALSE
    /\ applier' = "none"
    /\ executed' = RefuseExecutes
    /\ UNCHANGED loaded

Purge ==
    /\ phase = 1
    /\ phase' = IF LoseType THEN 6 ELSE 2
    /\ UNCHANGED <<source, shell, loaded, executed, applier>>

Use ==
    /\ phase = 2
    /\ phase' = IF SkipUse THEN 4 ELSE 3
    /\ UNCHANGED <<source, shell, loaded, executed, applier>>

Load ==
    /\ phase = 3
    /\ loaded' \in BOOLEAN
    /\ phase' = 4
    /\ UNCHANGED <<source, shell, executed, applier>>

Exec ==
    /\ phase = 4
    /\ loaded \/ ExecAfterFailedLoad
    /\ phase' = 5
    /\ executed' = TRUE
    /\ UNCHANGED <<source, shell, loaded, applier>>

Stop ==
    /\ phase = 4
    /\ ~loaded
    /\ phase' = 5
    /\ UNCHANGED <<source, shell, loaded, executed, applier>>

Idle ==
    /\ phase = 5
    /\ UNCHANGED vars

Next ==
    \/ LocateFound
    \/ LocateMissed
    \/ Purge
    \/ Use
    \/ Load
    \/ Exec
    \/ Stop
    \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in 0..5
    /\ source \in 0..3
    /\ shell \in BOOLEAN
    /\ loaded \in BOOLEAN
    /\ executed \in BOOLEAN
    /\ applier \in {"none", "python", "shell"}

NoShell == ~shell

SetupFirst == phase > 0 /\ source # 3 => source = 1

ExecNeedsLoad == ~(phase = 5 /\ source # 3 /\ ~loaded /\ executed)

RefusedStays == ~(source = 3 /\ executed)

CommandAfterLoad == executed => loaded

PythonApplier == applier \in {"none", "python"}

OpsInOrder ==
    [][
        \/ phase' = phase
        \/ phase' = phase + 1
        \/ phase = 0 /\ phase' = 5
    ]_vars
====

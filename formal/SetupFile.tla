---- MODULE SetupFile ----
\* Models applySetupFile in zig/module_setup.zig.
EXTENDS Naturals

CONSTANTS TakeAmbient, AssignedFirst, ReadLeftover, LoseType

VARIABLES decided, result, beside, modulesIn, sourced, assignedLmod, lmodReady, assignedModules, modulesReady, ambientLmod, ambientModules, leftover

vars == <<decided, result, beside, modulesIn, sourced, assignedLmod, lmodReady, assignedModules, modulesReady, ambientLmod, ambientModules, leftover>>

inputs == <<beside, modulesIn, sourced, assignedLmod, lmodReady, assignedModules, modulesReady, ambientLmod, ambientModules, leftover>>

Init ==
    /\ decided = FALSE
    /\ result = "none"
    /\ beside \in BOOLEAN
    /\ modulesIn \in BOOLEAN
    /\ sourced \in BOOLEAN
    /\ assignedLmod \in BOOLEAN
    /\ lmodReady \in BOOLEAN
    /\ assignedModules \in BOOLEAN
    /\ modulesReady \in BOOLEAN
    /\ ambientLmod \in BOOLEAN
    /\ ambientModules \in BOOLEAN
    /\ leftover \in BOOLEAN

Decide ==
    /\ ~decided
    /\ decided' = TRUE
    /\ result' =
        IF LoseType THEN "lost"
        ELSE IF beside THEN "lmod"
        ELSE IF modulesIn THEN "modules"
        ELSE IF AssignedFirst /\ assignedLmod /\ lmodReady THEN "lmod"
        ELSE IF AssignedFirst /\ assignedModules /\ modulesReady THEN "modules"
        ELSE IF sourced THEN "sourced"
        ELSE IF assignedLmod /\ lmodReady /\ ~(ReadLeftover /\ leftover) THEN "lmod"
        ELSE IF assignedModules /\ modulesReady /\ ~(ReadLeftover /\ leftover) THEN "modules"
        ELSE IF TakeAmbient /\ (ambientLmod \/ ambientModules) THEN "ambient"
        ELSE "none"
    /\ UNCHANGED inputs

Idle ==
    /\ decided
    /\ UNCHANGED vars

Next == Decide \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ decided \in BOOLEAN
    /\ result \in {"lmod", "modules", "sourced", "ambient", "none"}
    /\ beside \in BOOLEAN
    /\ modulesIn \in BOOLEAN
    /\ sourced \in BOOLEAN
    /\ assignedLmod \in BOOLEAN
    /\ lmodReady \in BOOLEAN
    /\ assignedModules \in BOOLEAN
    /\ modulesReady \in BOOLEAN
    /\ ambientLmod \in BOOLEAN
    /\ ambientModules \in BOOLEAN
    /\ leftover \in BOOLEAN

NoAmbient == result # "ambient"

UnnamedSetupRefuses ==
    (decided /\ ~beside /\ ~modulesIn /\ ~sourced /\ ~assignedLmod /\ ~assignedModules) => result = "none"

SourcedBeforeAssigned ==
    (decided /\ ~beside /\ ~modulesIn /\ sourced) => result = "sourced"

AssignedSurvivesSource ==
    /\ (decided /\ ~beside /\ ~modulesIn /\ ~sourced /\ assignedLmod /\ lmodReady) => result = "lmod"
    /\ (decided /\ ~beside /\ ~modulesIn /\ ~sourced /\ ~(assignedLmod /\ lmodReady) /\ assignedModules /\ modulesReady) => result = "modules"
====

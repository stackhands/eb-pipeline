---- MODULE ScratchGate ----
\* Models staysInside in zig/fuzz_scratch.zig.
\* A fuzz open of a path with a NUL byte, an absolute path, a climb out of
\* the scratch root, or a symbolic link is refused.
\* manifestStays in zig/fuzz_files_test.zig uses that gate, so an absolute
\* manifest directory is not opened.
EXTENDS Naturals

CONSTANTS Gate, RefuseLink, RefuseAbsolute, TypeBroken

VARIABLES kind, phase, escaped

vars == <<kind, phase, escaped>>

Kinds == {"inside", "nul", "absolute", "climb", "link"}

Escapes == kind # "inside"

Accept ==
    IF ~Gate THEN TRUE
    ELSE IF kind = "link" THEN ~RefuseLink
    ELSE IF kind = "absolute" THEN ~RefuseAbsolute
    ELSE ~Escapes

Init ==
    /\ kind \in Kinds
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ escaped = FALSE

Open ==
    /\ phase = "start"
    /\ phase' = IF Accept THEN "opened" ELSE "refused"
    \* = binds tighter than /\, so the conjunction has to be parenthesized.
    \* Otherwise Open is disabled for an inside path and no state is opened.
    /\ escaped' = (Accept /\ Escapes)
    /\ UNCHANGED kind

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Open \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ kind \in Kinds
    /\ phase \in {"start", "refused", "opened"}
    /\ escaped \in BOOLEAN

ScratchStaysInside == phase = "opened" => ~escaped

LinkRefused == kind = "link" => phase # "opened"

AbsoluteManifestRefused == kind = "absolute" => phase # "opened"
====

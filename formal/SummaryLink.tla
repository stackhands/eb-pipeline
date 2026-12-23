---- MODULE SummaryLink ----
\* Models openSummary in zig/summary.zig.
EXTENDS Naturals

CONSTANTS FollowLink

VARIABLES pathKind, opened, readSummary

vars == <<pathKind, opened, readSummary>>

Init ==
    /\ pathKind \in {"regular", "symlink"}
    /\ opened = "closed"
    /\ readSummary = FALSE

OpenRegular ==
    /\ opened = "closed"
    /\ pathKind = "regular"
    /\ opened' = "opened"
    /\ UNCHANGED <<pathKind, readSummary>>

OpenSymlink ==
    /\ opened = "closed"
    /\ pathKind = "symlink"
    /\ opened' = IF FollowLink THEN "opened" ELSE "refused"
    /\ UNCHANGED <<pathKind, readSummary>>

ReadSummary ==
    /\ opened = "opened"
    /\ readSummary' = TRUE
    /\ opened' = "read"
    /\ UNCHANGED pathKind

Done ==
    /\ opened \in {"refused", "read"}
    /\ UNCHANGED vars

Next == OpenRegular \/ OpenSymlink \/ ReadSummary \/ Done

Spec == Init /\ [][Next]_vars

\* A symbolic link at summary.json is never read.
SymlinkIsNotRead ==
    pathKind = "symlink" => ~readSummary
====

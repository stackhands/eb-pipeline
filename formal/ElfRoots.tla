---- MODULE ElfRoots ----
\* Models ebRootName in zig/elf_check.zig and lineSoftwareRoot in zig/plan.zig.
EXTENDS Naturals, Sequences

CONSTANTS UnderscoreDash, UnderscorePlus, KeepDot, LastFlag, TypeBroken

VARIABLES name, flags, piece, root, phase

vars == <<name, flags, piece, root, phase>>

Bytes == {"kept", "plus", "dash", "dot"}
Pieces == {"kept", "plus", "min"}
Flags == {"software", "install"}

RECURSIVE Piece(_)
Piece(b) ==
    CASE b = "plus" -> IF UnderscorePlus THEN <<"kept">> ELSE <<"plus">>
      [] b = "dash" -> IF UnderscoreDash THEN <<"kept">> ELSE <<"min">>
      [] b = "dot" -> IF KeepDot THEN <<"kept">> ELSE <<>>
      [] OTHER -> <<"kept">>

RECURSIVE NameOf(_)
NameOf(s) ==
    IF s = <<>> THEN <<>>
    ELSE Piece(Head(s)) \o NameOf(Tail(s))

Has(s, x) == \E i \in 1..Len(s) : s[i] = x

SoftwareRoot(s) ==
    IF LastFlag THEN
        IF s = <<>> THEN "none" ELSE s[Len(s)]
    ELSE IF Has(s, "software") THEN "software"
    ELSE IF Has(s, "install") THEN "install"
    ELSE "none"

Names == {
    <<"kept", "dash", "kept">>,
    <<"kept", "plus", "plus">>,
    <<"kept", "dot", "kept">>,
    <<"kept">>
}

FlagLines == {
    <<"software", "install">>,
    <<"install", "software">>,
    <<"install">>,
    <<"software">>,
    <<>>
}

Init ==
    /\ name \in Names
    /\ flags \in FlagLines
    /\ piece = <<>>
    /\ root = "none"
    /\ phase = "start"

Step ==
    /\ phase = "start"
    /\ piece' = NameOf(name)
    /\ root' = IF TypeBroken THEN "other" ELSE SoftwareRoot(flags)
    /\ phase' = "done"
    /\ UNCHANGED <<name, flags>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Step \/ Done]_vars

TypeOK ==
    /\ name \in Names
    /\ flags \in FlagLines
    /\ \A i \in 1..Len(piece) : piece[i] \in Pieces
    /\ root \in Flags \cup {"none"}
    /\ phase \in {"start", "done"}

HyphenBecomesMin ==
    (phase = "done" /\ name = <<"kept", "dash", "kept">>) => piece = <<"kept", "min", "kept">>

PlusBecomesPlus ==
    (phase = "done" /\ name = <<"kept", "plus", "plus">>) => piece = <<"kept", "plus", "plus">>

DotIsDropped ==
    (phase = "done" /\ name = <<"kept", "dot", "kept">>) => piece = <<"kept", "kept">>

SoftwareFlagIsKept ==
    (phase = "done" /\ Has(flags, "software")) => root = "software"
====

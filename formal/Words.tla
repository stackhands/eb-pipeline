---- MODULE Words ----
\* Models splitArgs in zig/list.zig, Shell.parse in zig/completions.zig
\* and parseLmodJson in zig/exec.zig.
\* splitArgs keeps a plain token as one word.
\* Shell.parse names bash, zsh and fish.
\* parseLmodJson reads an Lmod document whose status is true.
EXTENDS Naturals, Sequences

CONSTANTS CutPlain, AcceptOther, AcceptNoStatus, TypeBroken

VARIABLES token, shell, doc, phase, words, parsedShell, lmodOk

vars == <<token, shell, doc, phase, words, parsedShell, lmodOk>>

Bytes == {"plain", "space", "quote"}
Shells == {"bash", "zsh", "fish", "other"}
Docs == {"status", "nostatus", "notobject"}

IsPlain(t) == \A i \in 1..Len(t) : t[i] = "plain"

Split(t) ==
    IF CutPlain THEN [i \in 1..Len(t) |-> <<t[i]>>]
    ELSE IF IsPlain(t) THEN <<t>>
    ELSE <<>>

ParseShell(s) ==
    IF s = "other" THEN IF AcceptOther THEN "other" ELSE "none"
    ELSE s

ParseLmod(d) ==
    CASE d = "status" -> TRUE
      [] d = "nostatus" -> AcceptNoStatus
      [] d = "notobject" -> FALSE

Init ==
    /\ token \in [1..2 -> Bytes]
    /\ shell \in Shells
    /\ doc \in Docs
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ words = <<>>
    /\ parsedShell = "none"
    /\ lmodOk = FALSE

Read ==
    /\ phase = "start"
    /\ words' = Split(token)
    /\ parsedShell' = ParseShell(shell)
    /\ lmodOk' = ParseLmod(doc)
    /\ phase' = "read"
    /\ UNCHANGED <<token, shell, doc>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Read \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ token \in [1..2 -> Bytes]
    /\ shell \in Shells
    /\ doc \in Docs
    /\ phase \in {"start", "read"}
    /\ parsedShell \in Shells \cup {"none"}
    /\ lmodOk \in BOOLEAN

PlainTokenKept == (phase = "read" /\ IsPlain(token)) => words = <<token>>

ShellNamed == phase = "read" => parsedShell = IF shell = "other" THEN "none" ELSE shell

LmodStatusRead == phase = "read" => lmodOk = (doc = "status")
====

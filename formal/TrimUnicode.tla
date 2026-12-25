---- MODULE TrimUnicode ----
\* Models the trailing trim of trimUnicode in zig/list.zig.
\* An invalid UTF-8 tail is kept and decoding does not abort.
\* Valid Unicode whitespace at the end is trimmed.
EXTENDS Naturals, Sequences

CONSTANTS Guarded, DropUnicode, TypeBroken

VARIABLES input, phase, result, aborted

vars == <<input, phase, result, aborted>>

Octets == {"letter", "space", "lead2", "nbsp", "cont", "lead3", "bad"}

Inputs ==
    {<<a>> : a \in Octets}
    \cup {<<a, b>> : a \in Octets, b \in Octets}
    \cup {<<a, b, c>> : a \in Octets, b \in Octets, c \in Octets}

IsCont(b) == b \in {"nbsp", "cont"}

SeqLen(b) ==
    CASE b \in {"letter", "space"} -> 1
      [] b = "lead2" -> 2
      [] b = "lead3" -> 3
      [] OTHER -> 0

RECURSIVE Prev(_, _)
Prev(s, i) == IF i > 1 /\ IsCont(s[i]) THEN Prev(s, i - 1) ELSE i

TailOf(s, n) == SubSeq(s, Prev(s, n), n)

LengthMatches(t) == SeqLen(t[1]) = Len(t)

Valid(t) ==
    \/ t \in {<<"letter">>, <<"space">>, <<"lead2", "nbsp">>, <<"lead2", "cont">>}
    \/ (Len(t) = 3 /\ t[1] = "lead3" /\ IsCont(t[2]) /\ IsCont(t[3]))

UnicodeWhite(t) == t = <<"space">> \/ t = <<"lead2", "nbsp">>

White(t) == t = <<"space">> \/ (DropUnicode /\ t = <<"lead2", "nbsp">>)

RECURSIVE TrimTo(_, _)
TrimTo(s, n) ==
    IF n = 0 THEN [end |-> 0, aborted |-> FALSE]
    ELSE
        LET p == Prev(s, n)
            t == SubSeq(s, p, n)
        IN IF ~LengthMatches(t) THEN [end |-> n, aborted |-> ~Guarded]
           ELSE IF Valid(t) /\ White(t) THEN TrimTo(s, p - 1)
           ELSE [end |-> n, aborted |-> FALSE]

Init ==
    /\ input \in Inputs
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ result = input
    /\ aborted = FALSE

Trim ==
    /\ phase = "start"
    /\ LET t == TrimTo(input, Len(input))
       IN /\ result' = SubSeq(input, 1, t.end)
          /\ aborted' = t.aborted
    /\ phase' = "trimmed"
    /\ UNCHANGED input

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Trim \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ input \in Inputs
    /\ phase \in {"start", "trimmed"}
    /\ aborted \in BOOLEAN

TrimNoAbort == phase = "trimmed" => ~aborted

InvalidTailKept ==
    (phase = "trimmed" /\ ~Valid(TailOf(input, Len(input)))) => (~aborted /\ result = input)

TrailingSpaceTrimmed ==
    LET t == TailOf(input, Len(input))
    IN (phase = "trimmed" /\ Valid(t) /\ UnicodeWhite(t)) => Len(result) < Len(input)
====

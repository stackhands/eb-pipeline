---- MODULE FuzzInputs ----
\* Models the fuzz build step and the codecs the fuzz tests check.
\* The fuzz step runs in safe optimization with a bounded limit.
\* writeJsonString in zig/common.zig round trips.
\* parseReport in zig/batch.zig keeps exit_code inside 32 bits.
EXTENDS Naturals, Sequences

CONSTANTS Mode, Limit, ReplayEmpty, JsonDrops, ExitWide, TypeBroken

VARIABLES phase, mode, limit, replayed, text, encoded, exit

vars == <<phase, mode, limit, replayed, text, encoded, exit>>

Bytes == {"plain", "quote", "slash", "ctrl"}
Codes == {"below", "min", "zero", "max", "above"}
Fits == {"min", "zero", "max"}

Encode(b) == IF b = "plain" THEN "plain" ELSE IF JsonDrops THEN "plain" ELSE b

Init ==
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ mode = Mode
    /\ limit = Limit
    /\ replayed = <<>>
    /\ text \in [1..3 -> Bytes]
    /\ encoded = <<>>
    /\ exit \in Codes

EncodeText ==
    /\ phase = "start"
    /\ encoded' = [i \in 1..3 |-> Encode(text[i])]
    /\ phase' = "encoded"
    /\ UNCHANGED <<mode, limit, replayed, text, exit>>

Replay ==
    /\ phase = "encoded"
    /\ replayed' = IF ReplayEmpty THEN <<1, 2, 0>> ELSE <<1, 2>>
    /\ phase' = "done"
    /\ UNCHANGED <<mode, limit, text, encoded, exit>>

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == EncodeText \/ Replay \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "encoded", "done"}
    /\ exit \in Codes

FuzzUsesSafe == mode = "safe"

FuzzBounded == (limit > 0) /\ (limit =< 1000000)

CorpusReplayed == phase = "done" => replayed = <<1, 2, 0>>

JsonRoundTrip == phase # "start" => encoded = text

ReportExit == IF ExitWide THEN exit ELSE IF exit \in Fits THEN exit ELSE "refused"

ReportExitFits == ReportExit = "refused" \/ ReportExit \in Fits
====

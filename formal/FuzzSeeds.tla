---- MODULE FuzzSeeds ----
\* Models raw, checkFile and checkDir in zig/fuzz_corpus.zig and gateRuns in build.zig.
EXTENDS Naturals, Sequences

CONSTANTS LoseBytes, SwapOrder, IgnoreName, IgnoreContent, IgnoreOther, UngatedRun, TypeBroken

Seeds == {<<"text", "binary">>, <<"binary", "text">>}
Entries == {"text", "binaryname", "binarycontent", "other"}
Corpora == {<<a>> : a \in Entries} \cup {<<a, b>> : a \in Entries, b \in Entries}
Runs == {1, 2}

Accepts(e) ==
    CASE e = "binaryname" -> IgnoreName
      [] e = "binarycontent" -> IgnoreContent
      [] e = "other" -> IgnoreOther
      [] OTHER -> TRUE

Holds(files, e) == \E i \in 1..Len(files) : files[i] = e

VARIABLES phase, seeds, stored, files, at, refused, started

vars == <<phase, seeds, stored, files, at, refused, started>>

Init ==
    /\ phase = "move"
    /\ seeds \in Seeds
    /\ stored = <<>>
    /\ files \in Corpora
    /\ at = 1
    /\ refused = FALSE
    /\ started = {}

Move ==
    /\ phase = "move"
    /\ phase' = IF TypeBroken THEN "lost" ELSE "scan"
    /\ stored' = IF LoseBytes THEN <<"lost", "lost">>
                 ELSE IF SwapOrder THEN <<seeds[2], seeds[1]>>
                 ELSE seeds
    /\ UNCHANGED <<seeds, files, at, refused, started>>

Scan ==
    /\ phase = "scan"
    /\ at <= Len(files)
    /\ IF Accepts(files[at])
         THEN /\ at' = at + 1
              /\ UNCHANGED <<phase, refused>>
         ELSE /\ phase' = "checked"
              /\ refused' = TRUE
              /\ UNCHANGED at
    /\ UNCHANGED <<seeds, stored, files, started>>

Scanned ==
    /\ phase = "scan"
    /\ at > Len(files)
    /\ phase' = "checked"
    /\ UNCHANGED <<seeds, stored, files, at, refused, started>>

Start(r) ==
    /\ phase = "checked"
    /\ r \notin started
    /\ (~refused \/ (UngatedRun /\ r = 2))
    /\ started' = started \cup {r}
    /\ UNCHANGED <<phase, seeds, stored, files, at, refused>>

Next == Move \/ Scan \/ Scanned \/ (\E r \in Runs : Start(r))

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"move", "scan", "checked"}
    /\ seeds \in Seeds
    /\ Len(stored) \in {0, 2}
    /\ files \in Corpora
    /\ at \in 1..3
    /\ refused \in BOOLEAN
    /\ started \subseteq Runs

SeedsKept ==
    phase # "move" =>
        /\ Len(stored) = Len(seeds)
        /\ {stored[i] : i \in 1..Len(stored)} = {seeds[i] : i \in 1..Len(seeds)}

OrderKept == phase # "move" => stored = seeds

BinaryNameRefused == phase = "checked" /\ Holds(files, "binaryname") => refused

BinaryContentRefused == phase = "checked" /\ Holds(files, "binarycontent") => refused

OtherEntryRefused == phase = "checked" /\ Holds(files, "other") => refused

EveryRunGated ==
    started # {} => phase = "checked" /\ \A i \in 1..Len(files) : files[i] = "text"
====

---- MODULE LeakRelease ----
\* Models the owned memory of parseItem in zig/batch.zig and digestFromLog in zig/resume.zig.
\* A rejected parseItem releases argv and env_map, and an accepted one hands them over.
\* digestFromLog releases the log text, the hash file and a formatted OS error.
\* load in zig/resume.zig shares the release of a formatted OS error.
EXTENDS Naturals, Sequences

CONSTANTS ReleaseArgv, ReleaseEnv, HandItem, ReleaseLog, ReleaseHash, ReleaseOs, HandDigest, TypeBroken

VARIABLES args, env, item, log, count, hashes, digest, phase

vars == <<args, env, item, log, count, hashes, digest, phase>>

ArgLists == {<<a, b, c>> : a, b, c \in {"text", "other"}}
Envs == {"absent", "notObject", "good", "bad", "goodThenBad"}
Reads == {"missing", "notRegular", "empty", "full"}
Counts == {"absent", "unfinished", "complete"}
Holds == {"released", "held", "handed"}

ArgvOk(s) == \A i \in 1..Len(s) : s[i] = "text"
ArgvOwned(s) == s[1] = "text"
EnvOk(e) == e \in {"absent", "good"}
EnvOwned(e) == e \in {"good", "goodThenBad"}

ItemHold(release, hand, owned, accepted) ==
    IF ~owned THEN "released"
    ELSE IF accepted THEN IF hand THEN "handed" ELSE "released"
    ELSE IF release THEN "released" ELSE "held"

ItemOf(s, e) ==
    LET ok == ArgvOk(s) /\ EnvOk(e)
    IN [argv |-> ItemHold(ReleaseArgv, HandItem, ArgvOwned(s), ok),
        env |-> ItemHold(ReleaseEnv, HandItem, ArgvOk(s) /\ EnvOwned(e), ok),
        out |-> IF ok THEN "accepted" ELSE "rejected"]

ReadOk(f) == f \in {"empty", "full"}

Drop(release, owned) == IF owned /\ ~release THEN "held" ELSE "released"

DigestOf(l, c, h) ==
    LET res == IF HandDigest THEN "handed" ELSE "released"
        logText == IF ReadOk(l) THEN Drop(ReleaseLog, TRUE) ELSE "released"
    IN IF ~ReadOk(l) THEN
           [logText |-> "released", hashFile |-> "released",
            osError |-> Drop(ReleaseOs, l = "missing"), result |-> res, out |-> "failed"]
       ELSE IF c = "absent" THEN
           [logText |-> logText, hashFile |-> "released",
            osError |-> "released", result |-> res, out |-> "failed"]
       ELSE IF c = "unfinished" THEN
           [logText |-> logText, hashFile |-> "released",
            osError |-> "released", result |-> res, out |-> "refused"]
       ELSE IF ~ReadOk(h) THEN
           [logText |-> logText, hashFile |-> "released",
            osError |-> Drop(ReleaseOs, h = "missing"), result |-> res, out |-> "failed"]
       ELSE IF h = "empty" THEN
           [logText |-> logText, hashFile |-> Drop(ReleaseHash, TRUE),
            osError |-> "released", result |-> res, out |-> "refused"]
       ELSE
           [logText |-> logText, hashFile |-> Drop(ReleaseHash, TRUE),
            osError |-> "released", result |-> res, out |-> "digest"]

Init ==
    /\ args \in ArgLists
    /\ env \in Envs
    /\ log \in Reads
    /\ count \in Counts
    /\ hashes \in Reads
    /\ item = [argv |-> "released", env |-> "released", out |-> "pending"]
    /\ digest = [logText |-> "released", hashFile |-> "released",
                  osError |-> "released", result |-> "released", out |-> "pending"]
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"

Run ==
    /\ phase = "start"
    /\ item' = ItemOf(args, env)
    /\ digest' = DigestOf(log, count, hashes)
    /\ phase' = "done"
    /\ UNCHANGED <<args, env, log, count, hashes>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Run \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ args \in ArgLists
    /\ env \in Envs
    /\ log \in Reads
    /\ count \in Counts
    /\ hashes \in Reads
    /\ phase \in {"start", "done"}
    /\ item.argv \in Holds
    /\ item.env \in Holds
    /\ item.out \in {"pending", "rejected", "accepted"}
    /\ digest.logText \in Holds
    /\ digest.hashFile \in Holds
    /\ digest.osError \in Holds
    /\ digest.result \in Holds
    /\ digest.out \in {"pending", "failed", "refused", "digest"}

RejectedItemReleasesArgv ==
    (phase = "done" /\ item.out = "rejected") => item.argv = "released"

RejectedItemReleasesEnv ==
    (phase = "done" /\ item.out = "rejected") => item.env = "released"

AcceptedItemHandsOver ==
    (phase = "done" /\ item.out = "accepted") =>
        /\ (ArgvOwned(args) => item.argv = "handed")
        /\ (EnvOwned(env) => item.env = "handed")

DigestReleasesLog == phase = "done" => digest.logText = "released"

DigestReleasesHash == phase = "done" => digest.hashFile = "released"

DigestReleasesOsError == phase = "done" => digest.osError = "released"

DigestHandsResult == phase = "done" => digest.result = "handed"
====

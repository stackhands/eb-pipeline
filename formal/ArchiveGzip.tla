---- MODULE ArchiveGzip ----
\* Models check in zig/cvmfs_archive.zig for plain and gzip archives.
\* A gzip of a tar that the check accepts is accepted.
\* A .tar.gz without the gzip magic, and a gzip followed by trailing bytes, are refused.
EXTENDS Naturals

CONSTANTS GzipAgrees, RefuseNotGzip, RefuseTrailing, TypeBroken

VARIABLES tar, packed, phase, plainOk, gzipOk

vars == <<tar, packed, phase, plainOk, gzipOk>>

Tars == {"valid", "broken"}
Packs == {"gzip", "notgzip", "trailing"}

PlainAccept == tar = "valid"

GzipAccept ==
    CASE packed = "gzip" -> GzipAgrees /\ tar = "valid"
      [] packed = "notgzip" -> ~RefuseNotGzip
      [] packed = "trailing" -> ~RefuseTrailing

Init ==
    /\ tar \in Tars
    /\ packed \in Packs
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ plainOk = FALSE
    /\ gzipOk = FALSE

Check ==
    /\ phase = "start"
    /\ plainOk' = PlainAccept
    /\ gzipOk' = GzipAccept
    /\ phase' = "checked"
    /\ UNCHANGED <<tar, packed>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Check \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ tar \in Tars
    /\ packed \in Packs
    /\ phase \in {"start", "checked"}
    /\ plainOk \in BOOLEAN
    /\ gzipOk \in BOOLEAN

GzipRoundTrip == (phase = "checked" /\ packed = "gzip") => gzipOk = plainOk

NotGzipRefused == (phase = "checked" /\ packed = "notgzip") => ~gzipOk

TrailingRefused == (phase = "checked" /\ packed = "trailing") => ~gzipOk
====

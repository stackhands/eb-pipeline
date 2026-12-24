---- MODULE StatusLineOrder ----
\* Models statusTextWith in zig/summary.zig.
\* selectedRuns in zig/summary.zig has already chosen this run.
\* cmdStatus in zig/eb_pipeline.zig passes --lines to statusTextWith.
\* Package 1 failed on target 1, package 2 succeeded on target 1, and package 3 is pending on target 2.
EXTENDS Naturals, Sequences

CONSTANTS AdmitSuccess, SkipFailed, Reverse, PrintWhenOff, ListOnError, LinesBeforeTarget, DropRun, ErrorBecomesRun

VARIABLES showLines, readable, pc, k, out

vars == <<showLines, readable, pc, k, out>>

pkgOrder == IF Reverse THEN <<3, 1, 2>> ELSE <<1, 2, 3>>

statusOf(i) ==
    CASE i = 1 -> "failed"
      [] i = 2 -> "success"
      [] i = 3 -> "pending"

targetTok(i) == IF i = 3 THEN "t2" ELSE "t1"

pkgTok(i) ==
    CASE i = 1 -> "p1"
      [] i = 2 -> "p2"
      [] i = 3 -> "p3"

Add(seq, tok, on) == IF on THEN Append(seq, tok) ELSE seq

Has(seq, tok) == \E i \in 1..Len(seq) : seq[i] = tok

IsPkg(tok) == tok \in {"p1", "p2", "p3"}

IdOf(tok) ==
    CASE tok = "p1" -> 1
      [] tok = "p2" -> 2
      [] tok = "p3" -> 3

TargetOf(tok) ==
    CASE tok = "p1" -> "t1"
      [] tok = "p2" -> "t1"
      [] tok = "p3" -> "t2"

should(i) ==
    LET st == statusOf(i)
        unfinished == st # "success"
        kept == IF AdmitSuccess THEN TRUE
                ELSE IF SkipFailed /\ st = "failed" THEN FALSE
                ELSE unfinished
        shown == showLines \/ PrintWhenOff
    IN shown /\ kept

Init ==
    /\ showLines \in {TRUE, FALSE}
    /\ readable \in {TRUE, FALSE}
    /\ pc = "head"
    /\ k = 0
    /\ out = <<>>

EmitHead ==
    /\ pc = "head"
    /\ IF ~readable
         THEN /\ out' = <<IF ErrorBecomesRun THEN "run" ELSE "err">>
              /\ pc' = IF ListOnError THEN "walk" ELSE "done"
         ELSE /\ out' = IF DropRun /\ showLines THEN <<>> ELSE <<"run">>
              /\ pc' = "walk"
    /\ k' = 1
    /\ UNCHANGED <<showLines, readable>>

Step ==
    /\ pc = "walk"
    /\ k \in 1..3
    /\ LET i == pkgOrder[k]
           tgt == targetTok(i)
           pkg == pkgTok(i)
           take == should(i)
           needT == ~Has(out, tgt)
           next == IF LinesBeforeTarget
                   THEN Add(Add(out, pkg, take), tgt, needT)
                   ELSE Add(Add(out, tgt, needT), pkg, take)
       IN /\ out' = next
          /\ k' = k + 1
          /\ pc' = IF k = 3 THEN "done" ELSE pc
    /\ UNCHANGED <<showLines, readable>>

Done ==
    /\ pc = "done"
    /\ UNCHANGED vars

Next == EmitHead \/ Step \/ Done

Spec == Init /\ [][Next]_vars

SuccessStaysOut ==
    \A j \in 1..Len(out) : out[j] # "p2"

UnfinishedPresent ==
    (pc = "done" /\ readable /\ showLines) =>
        (Has(out, "p1") /\ Has(out, "p3"))

SummaryOrder ==
    \A a, b \in 1..Len(out) :
        (IsPkg(out[a]) /\ IsPkg(out[b]) /\ a < b) => (IdOf(out[a]) < IdOf(out[b]))

QuietWithoutLines ==
    ~showLines => (\A j \in 1..Len(out) : ~IsPkg(out[j]))

ErrorOmitsPackages ==
    ~readable => (\A j \in 1..Len(out) : ~IsPkg(out[j]))

TargetPrecedesPackage ==
    readable =>
        (\A j \in 1..Len(out) :
            IsPkg(out[j]) => (\E i \in 1..Len(out) : i < j /\ out[i] = TargetOf(out[j])))

RunLineStays ==
    (pc = "done" /\ readable) => Has(out, "run")

ErrorLineStays ==
    (pc # "head" /\ ~readable) => (out[1] = "err" /\ ~Has(out, "run"))

====

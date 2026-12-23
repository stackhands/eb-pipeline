---- MODULE ResultDuration ----
\* Models fromResult in zig/metrics.zig.
\* The model checker stores integers only through 2^31 - 1.
\* It cannot store 2^64, so these names stand for the seven durations.
EXTENDS Naturals, Integers, FiniteSets

CONSTANTS SkipLimit, DropFinite, DropSign, RefuseAll

Samples == {
  [label |-> "zero", finite |-> TRUE, neg |-> FALSE, over |-> FALSE],
  [label |-> "one", finite |-> TRUE, neg |-> FALSE, over |-> FALSE],
  [label |-> "below", finite |-> TRUE, neg |-> FALSE, over |-> FALSE],
  [label |-> "limit", finite |-> TRUE, neg |-> FALSE, over |-> TRUE],
  [label |-> "above", finite |-> TRUE, neg |-> FALSE, over |-> TRUE],
  [label |-> "neg", finite |-> TRUE, neg |-> TRUE, over |-> FALSE],
  [label |-> "nonfinite", finite |-> FALSE, neg |-> FALSE, over |-> FALSE]
}

SampleSlots == 0..6

VARIABLES phase, sample, kept

vars == <<phase, sample, kept>>

RealFits(s) ==
  /\ s.finite
  /\ s.neg = FALSE
  /\ s.over = FALSE

FromResultKeeps(s) ==
  LET finiteOk == IF DropFinite THEN TRUE ELSE s.finite
      signOk == IF DropSign THEN TRUE ELSE s.neg = FALSE
      limitOk == IF SkipLimit THEN TRUE ELSE s.over = FALSE
  IN ~RefuseAll /\ finiteOk /\ signOk /\ limitOk

Init ==
  /\ sample \in Samples
  /\ phase = "result"
  /\ kept = FALSE

Take ==
  /\ phase = "result"
  /\ kept' = FromResultKeeps(sample)
  /\ phase' = "summary"
  /\ UNCHANGED sample

Done ==
  /\ phase = "summary"
  /\ UNCHANGED vars

Next == Take \/ Done

Spec == Init /\ [][Next]_vars

SummaryKeeps ==
  phase = "summary" => (kept <=> RealFits(sample))

ASSUME Cardinality(Samples) = Cardinality(SampleSlots)
====

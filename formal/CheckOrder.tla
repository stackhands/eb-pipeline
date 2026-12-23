---- MODULE CheckOrder ----
\* Models combinedCode in zig/stack_checks.zig.
EXTENDS Naturals, Integers, Sequences, FiniteSets

CONSTANTS LastSignal, FailureBeforeUsage, Expected, Which, Sweep

SignalCodes == <<130, 2, 1, 143, 78, 75, 0, 4, 5>>
UsageCodes == <<0, 75, 4, 5, 78, 1, 2>>
TermCodes == <<1, 143, 2>>
FailureCodes == <<78, 1, 75>>
RefusalCodes == <<75, 78>>
PendingCodes == <<0, 75, 0>>
OtherCodes == <<75, 4, 9>>
LaterCodes == <<9, 4, 75>>
EmptyCodes == <<>>
ZeroCodes == <<0, 0>>
HighCodes == <<255, 75, 0>>
PreemptCodes == <<3, 130, 4>>
PairCodes == <<76, 77, 75>>
FullCodes == <<78, 2, 143, 130, 1, 75>>
AloneTerm == <<143>>
AlonePending == <<75>>

Named == {
  [name |-> "signal", seq |-> SignalCodes, want |-> 130],
  [name |-> "usage", seq |-> UsageCodes, want |-> 2],
  [name |-> "term", seq |-> TermCodes, want |-> 143],
  [name |-> "failure", seq |-> FailureCodes, want |-> 1],
  [name |-> "refusal", seq |-> RefusalCodes, want |-> 78],
  [name |-> "pending", seq |-> PendingCodes, want |-> 75],
  [name |-> "other", seq |-> OtherCodes, want |-> 4],
  [name |-> "later", seq |-> LaterCodes, want |-> 9],
  [name |-> "empty", seq |-> EmptyCodes, want |-> 1],
  [name |-> "zeros", seq |-> ZeroCodes, want |-> 1],
  [name |-> "high", seq |-> HighCodes, want |-> 255],
  [name |-> "preempt", seq |-> PreemptCodes, want |-> 130],
  [name |-> "pair", seq |-> PairCodes, want |-> 76],
  [name |-> "full", seq |-> FullCodes, want |-> 130],
  [name |-> "alone-term", seq |-> AloneTerm, want |-> 143],
  [name |-> "alone-pending", seq |-> AlonePending, want |-> 75]
}

SignalPick == [name |-> "signal", seq |-> SignalCodes, want |-> 130]
UsagePick == [name |-> "usage", seq |-> UsageCodes, want |-> 2]

VARIABLES i, best, done, picked

vars == <<i, best, done, picked>>

SingleCodes == IF Which = "signal" THEN SignalCodes ELSE UsageCodes
Codes == IF Sweep THEN picked.seq ELSE SingleCodes

Fold(b, c) ==
    IF c = 0 THEN b
    ELSE IF b = -1 THEN c
    ELSE IF LastSignal /\ (c = 130 \/ c = 143) THEN c
    ELSE IF c = 130 THEN 130
    ELSE IF b = 130 THEN b
    ELSE IF c = 143 THEN 143
    ELSE IF b = 143 THEN b
    ELSE IF FailureBeforeUsage /\ c = 1 THEN 1
    ELSE IF FailureBeforeUsage /\ b = 1 THEN b
    ELSE IF c = 2 THEN 2
    ELSE IF b = 2 THEN b
    ELSE IF c = 1 THEN 1
    ELSE IF b = 1 THEN b
    ELSE IF c = 78 THEN 78
    ELSE IF b = 78 THEN b
    ELSE IF b = 75 /\ c /= 75 THEN c
    ELSE IF c /= 75 /\ b /= 75 THEN b
    ELSE b

Init ==
    /\ i = 1
    /\ best = -1
    /\ done = FALSE
    /\ IF Sweep THEN picked \in Named
       ELSE picked = IF Which = "signal" THEN SignalPick ELSE UsagePick

Take ==
    /\ ~done
    /\ i <= Len(Codes)
    /\ best' = Fold(best, Codes[i])
    /\ i' = i + 1
    /\ UNCHANGED <<done, picked>>

Finish ==
    /\ ~done
    /\ i = Len(Codes) + 1
    /\ done' = TRUE
    /\ best' = IF best = -1 THEN 1 ELSE best
    /\ UNCHANGED <<i, picked>>

Rest ==
    /\ done
    /\ UNCHANGED vars

Next == Take \/ Finish \/ Rest

Spec == Init /\ [][Next]_vars

Want == IF Sweep THEN picked.want ELSE Expected
ResultIsExpected == done => best = Want

PickedInRange ==
    ~Sweep \/ (\A n \in 1..Len(picked.seq) : picked.seq[n] \in 0..255)

CodesInRange == \A n \in 1..Len(SingleCodes) : SingleCodes[n] \in 0..255

TraceNamed == Which \in {"signal", "usage"}

NamedCount == Cardinality(Named) = 16

ASSUME CodesInRange
ASSUME TraceNamed
ASSUME NamedCount
====

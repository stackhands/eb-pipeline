---- MODULE StatusDurations ----
\* Models lenientDuration, lenientStepDuration, stepDuration, stepDurationText, targetDuration, statusTextDurations and statusJsonDurations in zig/summary.zig and cmdStatus in zig/eb_pipeline.zig.
EXTENDS Naturals, Sequences

CONSTANTS DropMissing, HideInvalid, ShiftKnown, PlainSteps, SkipMissingSteps, BareLines, AllowCompare, TypeBroken

VARIABLES raws, durations, lines, compare, out, exit

vars == <<raws, durations, lines, compare, out, exit>>

Odd == {"absent", "null", "neg", "nonfinite", "wrong"}
Known == {"k0", "k1", "k2", "k3"}
Raw == Odd \cup Known
Shown == {"dash", "invalid"} \cup Known
Line == [kind : {"run", "target", "step", "package"}, shown : Shown \cup {"none"}]
Shift == [k \in Known |-> CASE k = "k0" -> "k1" [] k = "k1" -> "k2" [] k = "k2" -> "k3" [] OTHER -> "k0"]

Classify(r) ==
    IF r \in {"absent", "null"} THEN (IF DropMissing THEN "invalid" ELSE "dash")
    ELSE IF r \in {"neg", "nonfinite", "wrong"} THEN (IF HideInvalid THEN "dash" ELSE "invalid")
    ELSE IF ShiftKnown THEN Shift[r]
    ELSE r

Want(r) ==
    IF r \in {"absent", "null"} THEN "dash"
    ELSE IF r \in {"neg", "nonfinite", "wrong"} THEN "invalid"
    ELSE r

StepLines ==
    [i \in 1..Len(raws) |-> [kind |-> "step", shown |-> Classify(raws[i])]]

KeptSteps ==
    IF SkipMissingSteps
    THEN SelectSeq(StepLines, LAMBDA l : l.shown # "dash")
    ELSE StepLines

PackageLine ==
    [kind |-> "package", shown |-> IF durations /\ ~BareLines THEN Classify(raws[1]) ELSE "none"]

Emit ==
    <<[kind |-> "run", shown |-> "none"], [kind |-> "target", shown |-> Classify(raws[1])]>>
    \o (IF durations \/ PlainSteps THEN KeptSteps ELSE <<>>)
    \o (IF lines THEN <<PackageLine>> ELSE <<>>)

Init ==
    /\ raws \in {<<a, b>> : a, b \in Raw}
    /\ durations \in BOOLEAN
    /\ lines \in BOOLEAN
    /\ compare \in BOOLEAN
    /\ out = <<>>
    /\ exit = "pending"

Refuse ==
    /\ exit = "pending"
    /\ durations /\ compare /\ ~AllowCompare
    /\ exit' = "usage"
    /\ UNCHANGED <<raws, durations, lines, compare, out>>

Print ==
    /\ exit = "pending"
    /\ ~(durations /\ compare /\ ~AllowCompare)
    /\ out' = IF TypeBroken THEN Append(Emit, [kind |-> "step", shown |-> "k9"]) ELSE Emit
    /\ exit' = "ok"
    /\ UNCHANGED <<raws, durations, lines, compare>>

Done ==
    /\ exit # "pending"
    /\ UNCHANGED vars

Spec == Init /\ [][Refuse \/ Print \/ Done]_vars

TypeOK ==
    /\ raws \in {<<a, b>> : a, b \in Raw}
    /\ durations \in BOOLEAN
    /\ lines \in BOOLEAN
    /\ compare \in BOOLEAN
    /\ out \in Seq(Line)
    /\ exit \in {"pending", "usage", "ok"}

Steps == {i \in 1..Len(out) : out[i].kind = "step"}
Packages == {i \in 1..Len(out) : out[i].kind = "package"}

MissingIsDash ==
    \A i \in 1..Len(raws) : raws[i] \in {"absent", "null"} => Classify(raws[i]) = "dash"

InvalidIsNamed ==
    \A i \in 1..Len(raws) : raws[i] \in {"neg", "nonfinite", "wrong"} => Classify(raws[i]) = "invalid"

KnownKeepsValue ==
    \A i \in 1..Len(raws) : raws[i] \in Known => Classify(raws[i]) = raws[i]

PlainHasNoSteps ==
    (exit = "ok" /\ ~durations) =>
        /\ Steps = {}
        /\ \A i \in Packages : out[i].shown = "none"

EveryStepIsListed ==
    (exit = "ok" /\ durations) =>
        /\ Steps = 3..(2 + Len(raws))
        /\ \A i \in 1..Len(raws) : out[2 + i].shown = Want(raws[i])

LinesCarryDurations ==
    (exit = "ok" /\ durations /\ lines) =>
        \A i \in Packages : out[i].shown = Want(raws[1])

CompareRefusesDurations ==
    (exit # "pending" /\ durations /\ compare) => (exit = "usage" /\ out = <<>>)
====

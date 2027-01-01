---- MODULE SiteApproval ----
\* Models parse, listed and check in zig/site_approval.zig, loadText in zig/site.zig and approveSite, loadSiteText, runGates and cmdRun in zig/eb_pipeline.zig.
EXTENDS Naturals, Sequences

CONSTANTS TypeBroken, SkipCheck, RefuseAll, WrongRefusal, SkipBad, Reread, EarlyGate, AlwaysOn

Bodies == {"a", "b", "c"}
Lists == {<<>>, <<"a">>, <<"a", "b">>, <<"b", "c">>}

VARIABLES stage, enforced, malformed, approved, disk, edited, snap, checked, gate, plan, code

vars == <<stage, enforced, malformed, approved, disk, edited, snap, checked, gate, plan, code>>

Init ==
    /\ stage = "start"
    /\ enforced \in BOOLEAN
    /\ malformed \in BOOLEAN
    /\ approved \in Lists
    /\ disk \in Bodies
    /\ edited = FALSE
    /\ snap = "none"
    /\ checked = FALSE
    /\ gate = "none"
    /\ plan = "none"
    /\ code = 0

On == enforced \/ AlwaysOn

Listed(x) == \E i \in 1..Len(approved) : approved[i] = x

Passes(x) == (Listed(x) \/ SkipCheck) /\ ~RefuseAll

Edit ==
    /\ ~edited
    /\ stage \in {"read", "gate", "plan"}
    /\ \E x \in Bodies \ {disk} : disk' = x
    /\ edited' = TRUE
    /\ UNCHANGED <<stage, enforced, malformed, approved, snap, checked, gate, plan, code>>

Read ==
    /\ stage = "start"
    /\ snap' = disk
    /\ IF On /\ malformed /\ ~SkipBad
       THEN /\ stage' = "done"
            /\ code' = 2
            /\ UNCHANGED gate
       ELSE /\ stage' = IF TypeBroken THEN "lost" ELSE IF On THEN "read" ELSE "gate"
            /\ gate' = IF On /\ EarlyGate THEN disk ELSE gate
            /\ UNCHANGED code
    /\ UNCHANGED <<enforced, malformed, approved, disk, edited, checked, plan>>

Check ==
    /\ stage = "read"
    /\ IF Passes(snap)
       THEN /\ stage' = "gate"
            /\ checked' = TRUE
            /\ UNCHANGED code
       ELSE /\ stage' = "done"
            /\ code' = IF WrongRefusal THEN 2 ELSE 78
            /\ UNCHANGED checked
    /\ UNCHANGED <<enforced, malformed, approved, disk, edited, snap, gate, plan>>

Use == IF On /\ ~Reread THEN snap ELSE disk

Gate ==
    /\ stage = "gate"
    /\ gate' = Use
    /\ stage' = "plan"
    /\ UNCHANGED <<enforced, malformed, approved, disk, edited, snap, checked, plan, code>>

Plan ==
    /\ stage = "plan"
    /\ plan' = Use
    /\ stage' = "done"
    /\ UNCHANGED <<enforced, malformed, approved, disk, edited, snap, checked, gate, code>>

Done ==
    /\ stage = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Edit \/ Read \/ Check \/ Gate \/ Plan \/ Done]_vars

TypeOK ==
    /\ stage \in {"start", "read", "gate", "plan", "done"}
    /\ enforced \in BOOLEAN
    /\ malformed \in BOOLEAN
    /\ approved \in Lists
    /\ disk \in Bodies
    /\ edited \in BOOLEAN
    /\ snap \in Bodies \cup {"none"}
    /\ checked \in BOOLEAN
    /\ gate \in Bodies \cup {"none"}
    /\ plan \in Bodies \cup {"none"}
    /\ code \in {0, 2, 78}

Named(x) == x \in {approved[i] : i \in 1..Len(approved)}

OnlyApprovedRuns ==
    enforced => \A x \in {gate, plan} \ {"none"} : ~malformed /\ Named(x)

ApprovedRuns ==
    (enforced /\ ~malformed /\ stage = "done" /\ Named(snap)) => (code = 0 /\ plan # "none")

UnlistedRefused ==
    (enforced /\ ~malformed /\ stage = "done" /\ ~Named(snap)) => code = 78

MalformedIsUsage ==
    (enforced /\ malformed) => (gate = "none" /\ plan = "none" /\ (stage = "done" => code = 2))

SameBytesUsed ==
    enforced => \A x \in {gate, plan} \ {"none"} : x = snap

CheckBeforeUse ==
    (enforced /\ (gate # "none" \/ plan # "none")) => checked

DefaultUnchecked ==
    (~enforced /\ stage = "done") => (code = 0 /\ plan # "none")
====

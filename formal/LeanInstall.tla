---- MODULE LeanInstall ----
\* Models the formal step and addListingLean in build.zig.
EXTENDS Naturals

CONSTANTS SerialInstall, ReleaseFailedInstall

VARIABLES install, proofs

vars == <<install, proofs>>

Proofs == 1..3

Init ==
    /\ install = "pending"
    /\ proofs = [p \in Proofs |-> "pending"]

StartInstall ==
    /\ install = "pending"
    /\ install' = "running"
    /\ UNCHANGED proofs

FinishInstall ==
    /\ install = "running"
    /\ install' \in {"ok", "failed"}
    /\ UNCHANGED proofs

ProofAllowed ==
    \/ install = "ok"
    \/ ~SerialInstall
    \/ (ReleaseFailedInstall /\ install = "failed")

StartProof(p) ==
    /\ proofs[p] = "pending"
    /\ ProofAllowed
    /\ proofs' = [proofs EXCEPT ![p] = "running"]
    /\ UNCHANGED install

FinishProof(p) ==
    /\ proofs[p] = "running"
    /\ proofs' = [proofs EXCEPT ![p] = "done"]
    /\ UNCHANGED install

Idle ==
    /\ UNCHANGED vars

Next ==
    \/ StartInstall
    \/ FinishInstall
    \/ \E p \in Proofs : StartProof(p) \/ FinishProof(p)
    \/ Idle

Spec == Init /\ [][Next]_vars

ProofsWaitForInstall ==
    \A p \in Proofs : proofs[p] # "pending" => install \in {"ok", "failed"}

FailedInstallHoldsProofs ==
    install = "failed" => \A p \in Proofs : proofs[p] = "pending"

====

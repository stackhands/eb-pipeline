------------------------- MODULE VerifiedSourceCache -------------------------
\* One object, one name and one selected recipe per worker.
CONSTANTS Workers, Writers, Good, Bad, Missing, SkipVerify
VARIABLES phase, private, object, view, initial, lastWriter
vars == <<phase, private, object, view, initial, lastWriter>>
Bytes == {Good, Bad}
States == {"fetch", "check", "publish", "winner", "view", "consume", "done", "refused"}

Init ==
  /\ phase = [w \in Workers |-> "fetch"]
  /\ private = [w \in Workers |-> Missing]
  /\ object \in Bytes \cup {Missing}
  /\ view \in Bytes \cup {Missing}
  /\ initial = view
  /\ lastWriter = Missing

Fetch(w) ==
  /\ phase[w] = "fetch"
  /\ \E bytes \in (IF object = Missing THEN Bytes \cup {Missing} ELSE {object}) :
       /\ private' = [private EXCEPT ![w] = bytes]
       /\ phase' = [phase EXCEPT ![w] = IF bytes = Missing THEN "refused" ELSE "check"]
  /\ UNCHANGED <<object, view, initial, lastWriter>>

Check(w) ==
  /\ phase[w] = "check"
  /\ phase' = [phase EXCEPT ![w] =
       IF private[w] # Good /\ ~SkipVerify THEN "refused"
       ELSE IF w \in Writers THEN "publish" ELSE "consume"]
  /\ UNCHANGED <<private, object, view, initial, lastWriter>>

Publish(w) ==
  /\ phase[w] = "publish"
  /\ phase' = [phase EXCEPT ![w] = "winner"]
  /\ IF object = Missing
        THEN /\ object' = private[w]
             /\ lastWriter' = w
        ELSE UNCHANGED <<object, lastWriter>>
  /\ UNCHANGED <<private, view, initial>>

Winner(w) ==
  /\ phase[w] = "winner"
  /\ phase' = [phase EXCEPT ![w] = IF object = Good THEN "view" ELSE "refused"]
  /\ UNCHANGED <<private, object, view, initial, lastWriter>>

Bind(w) ==
  /\ phase[w] = "view"
  /\ IF view = Bad \/ object # Good
       THEN /\ phase' = [phase EXCEPT ![w] = "refused"]
            /\ UNCHANGED <<view, lastWriter>>
       ELSE /\ phase' = [phase EXCEPT ![w] = "consume"]
            /\ view' = Good
            /\ lastWriter' = w
  /\ UNCHANGED <<private, object, initial>>

Consume(w) ==
  /\ phase[w] = "consume"
  /\ phase' = [phase EXCEPT ![w] = "done"]
  /\ UNCHANGED <<private, object, view, initial, lastWriter>>

Step(w) == Fetch(w) \/ Check(w) \/ Publish(w) \/ Winner(w) \/ Bind(w) \/ Consume(w)
Fault ==
  /\ object # Missing
  /\ object' \in {Bad, Missing}
  /\ UNCHANGED <<phase, private, view, initial, lastWriter>>

Finished == \A w \in Workers : phase[w] \in {"done", "refused"}
Next == (\E w \in Workers : Step(w)) \/ Fault \/ (Finished /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ (\A w \in Workers : WF_vars(Step(w)))
TypeOK ==
  /\ phase \in [Workers -> States]
  /\ private \in [Workers -> Bytes \cup {Missing}]
  /\ object \in Bytes \cup {Missing}
  /\ view \in Bytes \cup {Missing}
NameStable == initial # Missing => view = initial
OnlyWriters == lastWriter \in Writers \cup {Missing}
SafeConsume == \A w \in Workers : phase[w] = "done" => private[w] = Good
Liveness == <>Finished
=============================================================================

---- MODULE LockOpen ----
\* Models openLock in zig/common.zig.
CONSTANTS
  RefuseOther, RefuseRegular, Creat, Replace,
  DropNonblock, DropNofollow, DropCloexec,
  TakeDir, TakeSocket, TakeDevice, TakeOpened, WaitOpened,
  PathOnly, TreatPathAsLock, ForceAbsent, Classify, JoinFifo

VARIABLES kind, outcome, nonblock, nofollow, cloexec, peer

vars == <<kind, outcome, nonblock, nofollow, cloexec, peer>>

Kinds == {
  "absent", "regular", "fifo", "openedFifo",
  "socket", "device", "dir", "symlink", "other"
}

Init ==
  /\ kind \in Kinds
  /\ outcome = "pending"
  /\ nonblock \in BOOLEAN
  /\ nofollow \in BOOLEAN
  /\ cloexec \in BOOLEAN
  /\ peer = "alone"

Open ==
  LET nb == IF DropNonblock THEN nonblock ELSE TRUE
      nf == IF DropNofollow THEN nofollow ELSE TRUE
      ce == IF DropCloexec THEN cloexec ELSE TRUE
  IN /\ outcome = "pending"
     /\ nonblock' = nb
     /\ nofollow' = nf
     /\ cloexec' = ce
     /\ outcome' =
          IF PathOnly
            THEN IF TreatPathAsLock THEN "taken" ELSE "path"
            ELSE IF kind = "absent"
              THEN IF ForceAbsent THEN "taken"
                   ELSE IF RefuseRegular THEN "refused"
                   ELSE IF Creat THEN "taken" ELSE "missing"
            ELSE IF kind = "regular"
              THEN IF RefuseRegular THEN "refused" ELSE "taken"
            ELSE IF kind = "fifo"
              THEN IF Replace THEN "taken"
                   ELSE IF ~nb THEN "waiting" ELSE "refused"
            ELSE IF kind = "openedFifo"
              THEN IF WaitOpened THEN "waiting"
                   ELSE IF TakeOpened \/ ~RefuseOther THEN "taken" ELSE "refused"
            ELSE IF kind = "symlink"
              THEN IF ~nf THEN "taken" ELSE "symlink"
            ELSE IF kind = "dir"
              THEN IF TakeDir THEN "taken" ELSE "dir"
            ELSE IF kind = "socket"
              THEN IF TakeSocket THEN "taken" ELSE "refused"
            ELSE IF kind = "device"
              THEN IF TakeDevice \/ ~RefuseOther THEN "taken" ELSE "refused"
            ELSE IF RefuseOther THEN "refused" ELSE "taken"
     /\ UNCHANGED kind
     /\ peer' = IF kind \in {"fifo", "openedFifo"} /\ (JoinFifo \/ ~Classify) THEN "joined" ELSE peer

Done ==
  /\ outcome # "pending"
  /\ UNCHANGED vars

Next == Open \/ Done

Spec == Init /\ [][Next]_vars

FifoLockReturns ==
  (kind = "fifo" /\ outcome # "pending") => (outcome # "waiting")

OtherLockIsRefused ==
  (kind \in {"fifo", "other"} /\ outcome # "pending") => (outcome = "refused")

RegularLockIsTaken ==
  (kind \in {"absent", "regular"} /\ outcome # "pending") => (outcome = "taken")

IdleFifoIsRefused ==
  (kind = "fifo" /\ nonblock /\ outcome # "pending") => (outcome = "refused")

OpenedFifoIsRefused ==
  (kind = "openedFifo" /\ outcome # "pending") => (outcome = "refused")

OpenedFifoDoesNotWait ==
  (kind = "openedFifo" /\ outcome # "pending") => (outcome # "waiting")

SymlinkIsNotFollowed ==
  (kind = "symlink" /\ outcome # "pending") => (outcome = "symlink")

DirectoryIsDir ==
  (kind = "dir" /\ outcome # "pending") => (outcome = "dir")

SocketIsRefused ==
  (kind = "socket" /\ outcome # "pending") => (outcome = "refused")

DeviceIsRefused ==
  (kind = "device" /\ outcome # "pending") => (outcome = "refused")

PathOpenIsNotALock ==
  (PathOnly /\ outcome # "pending") => (outcome # "taken")

AbsentWithoutCreate ==
  (kind = "absent" /\ ~Creat /\ outcome # "pending") => (outcome = "missing")

NonblockIsForced ==
  outcome # "pending" => nonblock

NofollowIsForced ==
  outcome # "pending" => nofollow

CloexecIsForced ==
  outcome # "pending" => cloexec

FifoPeerStays ==
  (kind \in {"fifo", "openedFifo"} /\ outcome # "pending") => (peer = "alone")
====

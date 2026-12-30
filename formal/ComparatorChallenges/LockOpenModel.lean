/-
  Data invariants for openLock in zig/common.zig.
-/

inductive Kind where
  | absent
  | regular
  | fifo
  | openedFifo
  | socket
  | device
  | dir
  | symlink
  | other
  deriving DecidableEq, Repr

inductive Outcome where
  | taken
  | refused
  | waiting
  | isDir
  | symLink
  | missing
  | pathOnly
  deriving DecidableEq, Repr

def openLock (nonblock : Bool) (refuseOther : Bool) (k : Kind) : Outcome :=
  match k with
  | Kind.absent => Outcome.taken
  | Kind.regular => Outcome.taken
  | Kind.fifo => if nonblock then Outcome.refused else Outcome.waiting
  | Kind.openedFifo => if refuseOther then Outcome.refused else Outcome.taken
  | Kind.socket => Outcome.refused
  | Kind.device => if refuseOther then Outcome.refused else Outcome.taken
  | Kind.dir => Outcome.isDir
  | Kind.symlink => Outcome.symLink
  | Kind.other => if refuseOther then Outcome.refused else Outcome.taken

def pathOpen (_k : Kind) : Outcome :=
  Outcome.pathOnly

def openAbsent (creat : Bool) : Outcome :=
  if creat then Outcome.taken else Outcome.missing

structure LockFlags where
  nonblock : Bool
  nofollow : Bool
  cloexec : Bool
deriving DecidableEq, Repr

def forceLockFlags (_flags : LockFlags) : LockFlags :=
  { nonblock := true, nofollow := true, cloexec := true }

def oWronly : Nat := 1
def oRdwr : Nat := 2
def oCreat : Nat := 64
def oExcl : Nat := 128
def oNonblock : Nat := 2048
def oNofollow : Nat := 131072
def oCloexec : Nat := 524288
def oPath : Nat := 2097152

def forcedBits : Nat := oNonblock ||| oNofollow ||| oCloexec

def lockWord (access creat excl : Nat) : Nat :=
  access ||| creat ||| excl ||| forcedBits

def sIfmt : Nat := 61440
def sIfifo : Nat := 4096
def sIfchr : Nat := 8192
def sIfdir : Nat := 16384
def sIfblk : Nat := 24576
def sIfreg : Nat := 32768
def sIflnk : Nat := 40960
def sIfsock : Nat := 49152

def enxio : Nat := 6
def ebadf : Nat := 9

def typeBits (mode : Nat) : Nat := mode &&& sIfmt

def regularMode (mode : Nat) : Bool := typeBits mode = sIfreg

def pathClear (word : Nat) : Bool := word &&& oPath = 0

inductive Join where
  | joined
  | leftAlone
  deriving DecidableEq, Repr

def classifyJoins (pathClassifies : Bool) (k : Kind) : Join :=
  match k with
  | Kind.fifo => if pathClassifies then Join.leftAlone else Join.joined
  | Kind.openedFifo => if pathClassifies then Join.leftAlone else Join.joined
  | _ => Join.leftAlone

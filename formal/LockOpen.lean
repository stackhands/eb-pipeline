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

theorem fifo_lock_returns :
    openLock true true Kind.fifo ≠ Outcome.waiting := by
  decide

theorem fifo_lock_is_refused :
    openLock true true Kind.fifo = Outcome.refused := by
  decide

theorem idle_fifo_is_refused :
    openLock true false Kind.fifo = Outcome.refused := by
  decide

theorem opened_fifo_is_refused :
    openLock true true Kind.openedFifo = Outcome.refused := by
  decide

theorem opened_fifo_does_not_wait :
    openLock false true Kind.openedFifo = Outcome.refused := by
  decide

theorem other_lock_is_refused :
    openLock true true Kind.other = Outcome.refused := by
  decide

theorem regular_lock_is_taken :
    openLock true true Kind.regular = Outcome.taken := by
  decide

theorem absent_lock_is_taken :
    openLock true true Kind.absent = Outcome.taken := by
  decide

theorem symlink_is_not_followed :
    openLock true true Kind.symlink = Outcome.symLink := by
  decide

theorem directory_lock_is_dir :
    openLock true true Kind.dir = Outcome.isDir := by
  decide

theorem socket_lock_is_refused :
    openLock true true Kind.socket = Outcome.refused := by
  decide

theorem socket_refused_without_type_check :
    openLock true false Kind.socket = Outcome.refused := by
  decide

theorem device_lock_is_refused :
    openLock true true Kind.device = Outcome.refused := by
  decide

def pathOpen (_k : Kind) : Outcome :=
  Outcome.pathOnly

theorem path_open_is_not_a_lock :
    pathOpen Kind.regular = Outcome.pathOnly ∧ pathOpen Kind.fifo = Outcome.pathOnly := by
  decide

def openAbsent (creat : Bool) : Outcome :=
  if creat then Outcome.taken else Outcome.missing

theorem absent_without_creat_is_not_taken :
    openAbsent false = Outcome.missing := by
  decide

structure LockFlags where
  nonblock : Bool
  nofollow : Bool
  cloexec : Bool
deriving DecidableEq, Repr

def forceLockFlags (_flags : LockFlags) : LockFlags :=
  { nonblock := true, nofollow := true, cloexec := true }

theorem open_lock_forces_nonblock :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nonblock = true := by
  decide

theorem open_lock_forces_nofollow :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nofollow = true := by
  decide

theorem open_lock_forces_cloexec :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).cloexec = true := by
  decide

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

theorem lock_open_numbers :
    forcedBits = 657408
      ∧ lockWord oWronly oCreat 0 = 657473
      ∧ lockWord oRdwr oCreat 0 = 657474
      ∧ lockWord oRdwr 0 0 = 657410
      ∧ lockWord oRdwr oCreat oExcl = 657602
      ∧ pathClear forcedBits = true
      ∧ pathClear 2752512 = false
      ∧ (657473 &&& oNonblock) = oNonblock
      ∧ typeBits 4480 = sIfifo
      ∧ typeBits 33188 = sIfreg
      ∧ regularMode 4480 = false
      ∧ regularMode 33188 = true
      ∧ regularMode (sIfchr ||| 384) = false
      ∧ regularMode (sIfblk ||| 384) = false
      ∧ regularMode (sIfsock ||| 384) = false
      ∧ regularMode (sIfdir ||| 493) = false
      ∧ regularMode (sIflnk ||| 511) = false
      ∧ enxio = 6
      ∧ ebadf = 9 := by
  decide

inductive Join where
  | joined
  | leftAlone
  deriving DecidableEq, Repr

def classifyJoins (pathClassifies : Bool) (k : Kind) : Join :=
  match k with
  | Kind.fifo => if pathClassifies then Join.leftAlone else Join.joined
  | Kind.openedFifo => if pathClassifies then Join.leftAlone else Join.joined
  | _ => Join.leftAlone

theorem classify_leaves_fifo_peer :
    classifyJoins true Kind.fifo = Join.leftAlone ∧ classifyJoins true Kind.openedFifo = Join.leftAlone := by
  decide

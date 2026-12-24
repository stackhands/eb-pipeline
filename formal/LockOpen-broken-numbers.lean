def oWronly : Nat := 1
def oRdwr : Nat := 2
def oCreat : Nat := 64
def oExcl : Nat := 128
def oNonblock : Nat := 0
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

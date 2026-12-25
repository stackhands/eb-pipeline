structure LockFlags where
  nonblock : Bool
  nofollow : Bool
  cloexec : Bool
deriving DecidableEq, Repr

def forceLockFlags (flags : LockFlags) : LockFlags :=
  { nonblock := flags.nonblock, nofollow := true, cloexec := true }

theorem open_lock_forces_nonblock :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nonblock = true := by
  decide

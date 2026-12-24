structure LockFlags where
  nonblock : Bool
  nofollow : Bool
  cloexec : Bool
deriving DecidableEq, Repr

def forceLockFlags (flags : LockFlags) : LockFlags :=
  { nonblock := true, nofollow := flags.nofollow, cloexec := true }

theorem open_lock_forces_nofollow :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nofollow = true := by
  decide

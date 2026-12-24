structure LockFlags where
  nonblock : Bool
  nofollow : Bool
  cloexec : Bool
deriving DecidableEq, Repr

def forceLockFlags (flags : LockFlags) : LockFlags :=
  { nonblock := true, nofollow := true, cloexec := flags.cloexec }

theorem open_lock_forces_cloexec :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).cloexec = true := by
  decide

import ComparatorChallenges.LockOpenModel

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

theorem path_open_is_not_a_lock :
    pathOpen Kind.regular = Outcome.pathOnly ∧ pathOpen Kind.fifo = Outcome.pathOnly := by
  decide

theorem absent_without_creat_is_not_taken :
    openAbsent false = Outcome.missing := by
  decide

theorem open_lock_forces_nonblock :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nonblock = true := by
  decide

theorem open_lock_forces_nofollow :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).nofollow = true := by
  decide

theorem open_lock_forces_cloexec :
    (forceLockFlags { nonblock := false, nofollow := false, cloexec := false }).cloexec = true := by
  decide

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

theorem classify_leaves_fifo_peer :
    classifyJoins true Kind.fifo = Join.leftAlone ∧ classifyJoins true Kind.openedFifo = Join.leftAlone := by
  decide

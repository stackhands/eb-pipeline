def fromResultRefuseAll (_finite : Bool) (_secs : Int) : Bool :=
  false

theorem accepts_zero :
    fromResultRefuseAll true 0 = true := by
  decide

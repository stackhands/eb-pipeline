def waitingLen : Nat := 10
def reasonLen : Nat := 33

def sliceEnd (lineLen : Nat) : Nat := lineLen - reasonLen + 1

def guardMatchesSlice (lineLen : Nat) : Bool :=
  (lineLen > waitingLen + reasonLen) == (waitingLen < sliceEnd lineLen)

theorem queued_slice_starts_before_it_ends :
    waitingLen + reasonLen - 1 = 42
    ∧ sliceEnd (waitingLen + reasonLen - 1) = 9
    ∧ waitingLen > sliceEnd (waitingLen + reasonLen - 1)
    ∧ sliceEnd (waitingLen + reasonLen) = waitingLen
    ∧ sliceEnd (waitingLen + reasonLen + 1) = 11
    ∧ waitingLen < sliceEnd (waitingLen + reasonLen + 1)
    ∧ (List.range 80).all guardMatchesSlice = true := by
  decide

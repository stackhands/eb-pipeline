inductive Arg where
  | status
  | dash
  | other
  deriving DecidableEq

def wraps : List Arg → Bool
  | [] => false
  | Arg.status :: _ => true
  | _ :: rest => wraps rest

theorem wraps_is_the_live_slurm_handshake :
    wraps [Arg.other, Arg.status, Arg.dash, Arg.other] = true
    ∧ wraps [Arg.other, Arg.other] = false
    ∧ wraps [Arg.other, Arg.status] = false
    ∧ wraps [] = false := by
  decide

def shardAccepted (status : Nat) : Bool :=
  status == 0 || status == 3 || status == 1

theorem shard_zero_is_accepted :
    shardAccepted 0 = true := by
  decide

theorem shard_three_is_accepted :
    shardAccepted 3 = true := by
  decide

theorem shard_one_is_refused :
    shardAccepted 1 = false := by
  decide

inductive Arg where
  | text
  | other
  deriving DecidableEq, Repr

inductive EnvSpec where
  | absent
  | notObject
  | good
  | bad
  | goodThenBad
  deriving DecidableEq, Repr

inductive Held where
  | released
  | held
  | handed
  deriving DecidableEq, Repr

inductive ItemOut where
  | rejected
  | accepted
  deriving DecidableEq, Repr

structure ItemState where
  argv : Held
  env : Held
  out : ItemOut
  deriving DecidableEq, Repr

def argvAccepted : List Arg → Bool
  | [] => true
  | .text :: rest => argvAccepted rest
  | .other :: _ => false

def argvOwned : List Arg → Bool
  | [] => false
  | .text :: _ => true
  | .other :: _ => false

def envAccepted : EnvSpec → Bool
  | .absent | .good => true
  | .notObject | .bad | .goodThenBad => false

def envOwned : EnvSpec → Bool
  | .good | .goodThenBad => true
  | .absent | .notObject | .bad => false

def itemHold (release hand owned : Bool) : ItemOut → Held
  | .rejected => if owned && !release then .held else .released
  | .accepted => if !owned then .released else if hand then .handed else .released

def itemRun (releaseArgv releaseEnv hand : Bool) (argv : List Arg) (env : EnvSpec) : ItemState :=
  let argvOk := argvAccepted argv
  let out : ItemOut := if argvOk && envAccepted env then .accepted else .rejected
  { argv := itemHold releaseArgv hand (argvOwned argv) out,
    env := itemHold releaseEnv hand (argvOk && envOwned env) out,
    out := out }

def itemModel (argv : List Arg) (env : EnvSpec) : ItemState :=
  itemRun true true false argv env


theorem accepted_item_hands_over (x y z : Arg) (e : EnvSpec) :
    (itemModel [x, y, z] e).out = .accepted →
      (argvOwned [x, y, z] = true → (itemModel [x, y, z] e).argv = .handed) ∧
      (envOwned e = true → (itemModel [x, y, z] e).env = .handed) := by
  cases x <;> cases y <;> cases z <;> cases e <;> decide

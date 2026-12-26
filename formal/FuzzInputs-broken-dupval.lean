inductive Held where
  | released
  | held
  | handed
  deriving DecidableEq, Repr

inductive EnvKey where
  | a
  | b
  deriving DecidableEq, Repr

inductive EnvVal where
  | one
  | two
  deriving DecidableEq, Repr

structure EnvPut where
  key : EnvKey
  val : EnvVal
  deriving DecidableEq, Repr

structure EnvPutState where
  spareKey : Held
  replacedVal : Held
  keptKey : Held
  keptVal : Held
  latest : EnvVal
  entries : Nat
  deriving DecidableEq, Repr

def envPutRun (releaseSpare releaseOld keepLatest : Bool) (first second : EnvPut) : EnvPutState :=
  if first.key == second.key then
    { spareKey := if releaseSpare then .released else .held,
      replacedVal := if releaseOld then .released else .held,
      keptKey := .handed,
      keptVal := .handed,
      latest := if keepLatest then second.val else first.val,
      entries := 1 }
  else
    { spareKey := .handed,
      replacedVal := .handed,
      keptKey := .handed,
      keptVal := .handed,
      latest := second.val,
      entries := 2 }

def envPutModel (first second : EnvPut) : EnvPutState :=
  envPutRun true false true first second


theorem duplicate_env_releases_replaced_value (k1 k2 : EnvKey) (v1 v2 : EnvVal) :
    k1 = k2 → (envPutModel ⟨k1, v1⟩ ⟨k2, v2⟩).replacedVal = .released := by
  cases k1 <;> cases k2 <;> cases v1 <;> cases v2 <;> decide

def popCount : List Bool → Nat
  | [] => 0
  | b :: rest => (if b then 1 else 0) + popCount rest

def maskCores (words : List (List Bool)) : Nat :=
  let n := words.foldl (fun acc w => acc + popCount w) 0
  n % 1024

def affinityCores (got : Option (List (List Bool))) : Nat :=
  match got with
  | none => 1
  | some words => maskCores words

def fullWord : List Bool := List.replicate 64 true

def fullMask : List (List Bool) := List.replicate 16 fullWord

def almostMask : List (List Bool) :=
  (false :: List.replicate 63 true) :: List.replicate 15 fullWord

theorem full_affinity_mask_is_counted :
    affinityCores (some fullMask) = 1024
      ∧ affinityCores (some almostMask) = 1023
      ∧ affinityCores none = 1
      ∧ maskCores [[true, true]] = 2
      ∧ maskCores [[true]] = 1
      ∧ maskCores [[false]] = 0
      ∧ maskCores [[]] = 0 := by
  decide +revert

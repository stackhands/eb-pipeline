/-
  Data invariants for combinedCode in zig/stack_checks.zig.
-/

def has (c : Int) : List Int → Bool
  | [] => false
  | x :: xs => x == c || has c xs

def firstOther : List Int → Option Int
  | [] => none
  | x :: xs =>
    if x != 0 && x != 130 && x != 143 && x != 2 && x != 1 && x != 78 && x != 75 then
      some x
    else
      firstOther xs

def combined (codes : List Int) : Int :=
  if has 130 codes then 130
  else if has 143 codes then 143
  else if has 2 codes then 2
  else if has 1 codes then 1
  else if has 78 codes then 78
  else
    match firstOther codes with
    | some c => c
    | none => if has 75 codes then 75 else 1

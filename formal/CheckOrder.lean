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

theorem sigint_wins (codes : List Int) (h : has 130 codes = true) :
    combined codes = 130 := by
  simp [combined, h]

theorem term_when_no_interrupt (codes : List Int)
    (h130 : has 130 codes = false) (h143 : has 143 codes = true) :
    combined codes = 143 := by
  simp [combined, h130, h143]

theorem usage_before_failure (codes : List Int)
    (h130 : has 130 codes = false) (h143 : has 143 codes = false) (h2 : has 2 codes = true) :
    combined codes = 2 := by
  simp [combined, h130, h143, h2]

theorem failure_before_refusal (codes : List Int)
    (h130 : has 130 codes = false) (h143 : has 143 codes = false)
    (h2 : has 2 codes = false) (h1 : has 1 codes = true) :
    combined codes = 1 := by
  simp [combined, h130, h143, h2, h1]

theorem refusal_before_other (codes : List Int)
    (h130 : has 130 codes = false) (h143 : has 143 codes = false)
    (h2 : has 2 codes = false) (h1 : has 1 codes = false) (h78 : has 78 codes = true) :
    combined codes = 78 := by
  simp [combined, h130, h143, h2, h1, h78]

theorem examples :
    combined [143, 130] = 130 ∧
    combined [130, 143, 2, 1] = 130 ∧
    combined [1, 143, 2] = 143 ∧
    combined [1, 78, 75, 2] = 2 ∧
    combined [2, 1] = 2 ∧
    combined [78, 1, 75] = 1 ∧
    combined [75, 78] = 78 ∧
    combined [0, 75, 0] = 75 ∧
    combined [75, 4, 9] = 4 ∧
    combined [9, 4, 75] = 9 ∧
    combined [] = 1 ∧
    combined [0, 0] = 1 ∧
    combined [130, 2, 1, 143, 78, 75, 0, 4, 5] = 130 ∧
    combined [0, 75, 4, 5, 78, 1, 2] = 2 ∧
    combined [255, 75, 0] = 255 ∧
    combined [3, 130, 4] = 130 ∧
    combined [76, 77, 75] = 76 ∧
    combined [78, 2, 143, 130, 1, 75] = 130 ∧
    combined [143] = 143 ∧
    combined [75] = 75 := by
  decide

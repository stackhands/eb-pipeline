def skipWs : List Char → List Char
  | [] => []
  | c :: cs => if c = ' ' || c = '\t' then skipWs cs else c :: cs

def takeWord : List Char → List Char × List Char
  | [] => ([], [])
  | c :: cs =>
    if c = ' ' || c = '\t' then ([], c :: cs)
    else
      let (w, rest) := takeWord cs
      (c :: w, rest)

def twoFields (line : List Char) : Option (String × String) :=
  let s1 := skipWs line
  let (w1, r1) := takeWord s1
  if w1.isEmpty then none else
    let s2 := skipWs r1
    let (w2, _) := takeWord s2
    if w2.isEmpty then none else some (String.ofList w1, String.ofList w2)

def stripStar (s : String) : String :=
  s

def linesOf (cs : List Char) : List (List Char) :=
  go cs [] []
where
  go : List Char → List Char → List (List Char) → List (List Char)
  | [], cur, acc => (cur.reverse :: acc).reverse
  | '\n' :: rest, cur, acc => go rest [] (cur.reverse :: acc)
  | c :: rest, cur, acc => go rest (c :: cur) acc

def checksumFor (sums name : String) : Option String :=
  go (linesOf sums.toList)
where
  go : List (List Char) → Option String
  | [] => none
  | line :: rest =>
    match twoFields line with
    | some (h, n) => if stripStar n = name then some h else go rest
    | none => go rest

theorem plain_name_matches :
    checksumFor "abc  SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem starred_name_matches :
    checksumFor "abc *SmokeStamp\n" "SmokeStamp" = some "abc" := by
  decide

theorem other_name_misses :
    checksumFor "abc  other\n" "SmokeStamp" = none := by
  decide

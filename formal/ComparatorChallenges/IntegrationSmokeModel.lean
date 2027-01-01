/-
  Data invariants for run, machine, makeWork and workDir in examples/integration-smoke.zig.
-/

inductive SmokeStep where
  | download
  | loadEessi
  | guard
  | prepare
  | stamp
  | failed
  | rotate
  | staged
  | plan
  | cvmfs
  | done
  deriving DecidableEq, Repr

def rank : SmokeStep → Nat
  | .download => 0
  | .loadEessi => 1
  | .guard => 2
  | .prepare => 3
  | .stamp => 4
  | .failed => 5
  | .rotate => 6
  | .staged => 7
  | .plan => 8
  | .cvmfs => 9
  | .done => 10

def mayFollow (earlier later : SmokeStep) : Bool :=
  decide (rank earlier < rank later)

def installAllowed (checked : Bool) (matched : Bool) : Bool :=
  checked && matched

inductive ReexecStep where
  | haveApptainer
  | hostDownload
  | exec
  | reuse
  | load
  deriving DecidableEq, Repr

def reexecRank : ReexecStep → Nat
  | .haveApptainer => 0
  | .hostDownload => 1
  | .exec => 2
  | .reuse => 3
  | .load => 4

def reexecFollows (earlier later : ReexecStep) : Bool :=
  decide (reexecRank earlier < reexecRank later)

def reuseAllowed (inside ready tools : Bool) : Bool :=
  inside && ready && tools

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
  match s.toList with
  | '*' :: cs => String.ofList cs
  | _ => s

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

def shardAccepted (status : Nat) : Bool :=
  status == 0 || status == 3

def stubRecorded (op : String) : Bool :=
  op == "list" || op == "transaction" || op == "publish" || op == "abort"

def stubTrace : String :=
  "list\ntransaction repo.example\nsync --marker\npublish repo.example\n"

def machineOf (m : String) : Option String :=
  if m == "x86_64" || m == "aarch64" then some m
  else if m == "arm64" then some "aarch64"
  else none

def machineName (unameOk : Bool) (uname _reused : String) : Option String :=
  if unameOk then machineOf uname else none

def absolutePath (p : String) : Bool :=
  match p.toList with
  | '/' :: _ => true
  | _ => false

def joinWork (cwd dir : String) : String :=
  if cwd == "/" then "/" ++ dir else cwd ++ "/" ++ dir

def workDir (cwd dir : String) : String :=
  if absolutePath dir then dir else joinWork cwd dir

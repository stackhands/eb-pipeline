inductive NameByte where
  | kept
  | plus
  | dash
  | dot
  deriving DecidableEq, Repr

inductive RootPiece where
  | kept
  | plus
  | min
  deriving DecidableEq, Repr

def ebRootPiece (b : NameByte) : List RootPiece :=
  match b with
  | .kept => [.kept]
  | .plus => [.plus]
  | .dash => [.kept]
  | .dot => []

def ebRootName (name : List NameByte) : List RootPiece :=
  name.flatMap ebRootPiece

theorem hyphen_becomes_min :
    ebRootName [.kept, .dash, .kept] = [.kept, .min, .kept] := by
  decide

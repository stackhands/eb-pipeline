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
  | .plus => [.kept]
  | .dash => [.min]
  | .dot => []

def ebRootName (name : List NameByte) : List RootPiece :=
  name.flatMap ebRootPiece

theorem plus_becomes_plus :
    ebRootName [.kept, .plus, .plus] = [.kept, .plus, .plus] := by
  decide

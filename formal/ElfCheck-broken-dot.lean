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
  | .dash => [.min]
  | .dot => [.kept]

def ebRootName (name : List NameByte) : List RootPiece :=
  name.flatMap ebRootPiece

theorem dot_is_dropped :
    ebRootName [.kept, .dot, .kept] = [.kept, .kept] := by
  decide

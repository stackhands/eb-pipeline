/-
  Data invariants for underRoot, originRelative, interpreterAllowed,
  libraryAllowed, inspect and ebRootName in zig/elf_check.zig, and for
  lineSoftwareRoot in zig/plan.zig.
-/
inductive ElfPlace where
  | eessi
  | install
  | origin
  | foreign
  | sibling
  deriving DecidableEq, Repr

inductive ElfKind where
  | plain
  | malformed
  | elf
  deriving DecidableEq, Repr

def elfInterpreterOk (p : ElfPlace) : Bool :=
  match p with
  | .eessi => true
  | .install => true
  | .origin => false
  | .foreign => false
  | .sibling => false

def elfLibraryOk (p : ElfPlace) : Bool :=
  match p with
  | .origin => true
  | other => elfInterpreterOk other

def elfInspect (kind : ElfKind) (interp : Option ElfPlace) (libs : List ElfPlace) : Bool :=
  match kind with
  | .plain => true
  | .malformed => false
  | .elf =>
    (match interp with
     | none => true
     | some p => elfInterpreterOk p) && libs.all elfLibraryOk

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
  | .dot => []

def ebRootName (name : List NameByte) : List RootPiece :=
  name.flatMap ebRootPiece

inductive RootFlag where
  | software
  | install
  deriving DecidableEq, Repr

def lineSoftwareRoot (flags : List RootFlag) : Option RootFlag :=
  if flags.contains .software then some .software
  else if flags.contains .install then some .install
  else none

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
  | .sibling => true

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

theorem sibling_prefix_is_refused :
    elfInterpreterOk .sibling = false ∧ elfLibraryOk .sibling = false := by
  decide

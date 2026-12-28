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
  | .eessi => false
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

theorem eessi_interpreter_is_accepted :
    elfInspect .elf (some .eessi) [.eessi, .install] = true := by
  rfl

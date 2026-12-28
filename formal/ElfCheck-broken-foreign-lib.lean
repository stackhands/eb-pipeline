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
  | .foreign => true
  | other => elfInterpreterOk other

def elfInspect (kind : ElfKind) (interp : Option ElfPlace) (libs : List ElfPlace) : Bool :=
  match kind with
  | .plain => true
  | .malformed => false
  | .elf =>
    (match interp with
     | none => true
     | some p => elfInterpreterOk p) && libs.all elfLibraryOk

theorem foreign_library_is_refused (interp : Option ElfPlace) (libs : List ElfPlace) :
    elfInspect .elf interp (.foreign :: libs) = false := by
  cases interp with
  | none => rfl
  | some p => cases p <;> rfl

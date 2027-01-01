/-
  Data invariants for runModuleExec in zig/native_exec.zig and for locate,
  applySetupFile, applyAssignments, modulesCmdAfter, eessiRoot and
  eessiLmod in zig/module_setup.zig.
  The module command is found without a shell, and the command runs only
  after the module operations succeed.
-/

inductive Source where
  | setup
  | siteLmod
  | lmod
  | modules
  | knownSetup
  | refused
  deriving DecidableEq, Repr

def choose (setupNamed siteLmod lmodFound knownFound : Bool) : Source :=
  if setupNamed then .setup
  else if siteLmod then .siteLmod
  else if lmodFound then .lmod
  else if knownFound then .knownSetup
  else .refused

def locate
    (setupNamed setupFound siteLmod lmodFound modulesFound knownFound : Bool) : Source :=
  if setupNamed then
    if setupFound then .setup else .refused
  else if siteLmod then .siteLmod
  else if lmodFound then .lmod
  else if modulesFound then .modules
  else if knownFound then .knownSetup
  else .refused

inductive SetupCommand where
  | lmod
  | modules
  | sourced
  | ambient
  | none
  deriving DecidableEq, Repr

def setupCommand
    (beside modulesIn sourced assignedLmod lmodReady assignedModules modulesReady _ambientLmod _ambientModules : Bool) : SetupCommand :=
  if beside then .lmod
  else if modulesIn then .modules
  else if sourced then .sourced
  else if assignedLmod && lmodReady then .lmod
  else if assignedModules && modulesReady then .modules
  else .none

inductive Phase where
  | locate
  | purge
  | use
  | load
  | exec
  | stop
  deriving DecidableEq, Repr

def startsShell (_ : Phase) : Bool := false

def phaseNext : Phase → Phase
  | .locate => .purge
  | .purge => .use
  | .use => .load
  | .load => .exec
  | .exec => .stop
  | .stop => .stop

def afterLocate (found : Bool) : Phase :=
  if found then .purge else .stop

def mayExec (purged : Bool) (loaded : Bool) (located : Bool) : Bool :=
  located && purged && loaded

inductive Kind where
  | lmod
  | modules
  deriving DecidableEq, Repr

inductive Runner where
  | lmodPython
  | modulecmdPython
  deriving DecidableEq, Repr

def runner : Kind → Runner
  | .lmod => .lmodPython
  | .modules => .modulecmdPython

inductive Applier where
  | lmodPython
  | modulecmdPython
  | shell
  deriving DecidableEq, Repr

def applier (kind : Kind) : Applier :=
  match kind with
  | .lmod => .lmodPython
  | .modules => .modulecmdPython

def shellRequested (_requested : Bool) : Bool :=
  false

inductive EessiRepo where
  | cvmfsRepo
  | publicRepo
  | initFileRepo
  deriving DecidableEq, Repr

def eessiRoot (cvmfsRepoSet : Bool) : EessiRepo :=
  if cvmfsRepoSet then .cvmfsRepo else .publicRepo

def eessiLmodRepo (cvmfsRepoSet : Bool) : EessiRepo :=
  eessiRoot cvmfsRepoSet

def eessiModulePathRepo (cvmfsRepoSet : Bool) : EessiRepo :=
  eessiRoot cvmfsRepoSet

def modulecmdOf : List (Bool × Bool) → Nat → Option Nat
  | [], _ => none
  | (inComment, executable) :: rest, i =>
    if !inComment && executable then some i else modulecmdOf rest (i + 1)

def assignedCommandReady (thisFileReady _sourcedLeftMissing : Bool) : Bool :=
  thisFileReady

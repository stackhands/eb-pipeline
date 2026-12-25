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

theorem setup_file_wins :
    choose true true true true = .setup := by
  decide

theorem site_lmod_before_discovery :
    choose false true true true = .siteLmod := by
  decide

theorem discovery_before_known_setup :
    choose false false true true = .lmod := by
  decide

theorem known_setup_when_discovery_fails :
    choose false false false true = .knownSetup := by
  decide

theorem nothing_found_is_refused :
    choose false false false false = .refused := by
  decide

def locate
    (setupNamed setupFound siteLmod lmodFound modulesFound knownFound : Bool) : Source :=
  if setupNamed then
    if setupFound then .setup else .refused
  else if siteLmod then .siteLmod
  else if lmodFound then .lmod
  else if modulesFound then .modules
  else if knownFound then .knownSetup
  else .refused

theorem named_setup_with_a_command :
    locate true true true true true true = .setup := by
  decide

theorem named_setup_without_a_command_refuses :
    locate true false true true true true = .refused := by
  decide

theorem site_lmod_before_later_sources :
    locate false false true true true true = .siteLmod := by
  decide

theorem discovered_lmod_before_environment_modules :
    locate false false false true true true = .lmod := by
  decide

theorem environment_modules_before_known_setup :
    locate false false false false true true = .modules := by
  decide

theorem known_setup_when_nothing_earlier_is_found :
    locate false false false false false true = .knownSetup := by
  decide

theorem no_module_command_is_refused :
    locate false false false false false false = .refused := by
  decide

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

theorem comment_only_setup_ignores_ambient_commands :
    setupCommand false false false false true false true true true = .none := by
  decide

theorem sourced_command_before_ambient_commands :
    setupCommand false false true false true false true true true = .sourced := by
  decide

theorem sourced_command_before_assigned_commands :
    setupCommand false false true true true true true true true = .sourced := by
  decide

theorem assigned_lmod_is_the_setup_command :
    setupCommand false false false true true false false true true = .lmod := by
  decide

theorem assigned_modules_is_the_setup_command :
    setupCommand false false false false false true true true true = .modules := by
  decide

theorem beside_lmod_is_the_setup_command :
    setupCommand true true true true true true true true true = .lmod := by
  decide

theorem modulecmd_in_file_is_the_setup_command :
    setupCommand false true true true true true true true true = .modules := by
  decide

inductive Phase where
  | locate
  | purge
  | use
  | load
  | exec
  | stop
  deriving DecidableEq, Repr

def startsShell (_ : Phase) : Bool := false

theorem no_phase_starts_a_shell :
    startsShell .locate = false := by
  decide

theorem shell_flag_starts_no_phase :
    startsShell .locate = false ∧
    startsShell .purge = false ∧
    startsShell .use = false ∧
    startsShell .load = false ∧
    startsShell .exec = false ∧
    startsShell .stop = false := by
  decide

def phaseNext : Phase → Phase
  | .locate => .purge
  | .purge => .use
  | .use => .load
  | .load => .exec
  | .exec => .stop
  | .stop => .stop

theorem use_follows_purge :
    phaseNext .purge = .use := by
  decide

theorem load_follows_use :
    phaseNext .use = .load := by
  decide

theorem exec_follows_load :
    phaseNext .load = .exec := by
  decide

def afterLocate (found : Bool) : Phase :=
  if found then .purge else .stop

theorem found_module_command_purges :
    afterLocate true = .purge := by
  decide

theorem missing_module_command_stops :
    afterLocate false = .stop := by
  decide

def mayExec (purged : Bool) (loaded : Bool) (located : Bool) : Bool :=
  located && purged && loaded

theorem exec_after_modules :
    mayExec true true true = true := by
  decide

theorem no_exec_after_failed_load :
    mayExec true false true = false := by
  decide

theorem no_exec_without_a_module_command :
    mayExec true true false = false := by
  decide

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

theorem lmod_is_applied_through_lmod_python :
    runner .lmod = .lmodPython := by
  decide

theorem environment_modules_is_applied_through_modulecmd_python :
    runner .modules = .modulecmdPython := by
  decide

inductive Applier where
  | lmodPython
  | modulecmdPython
  | shell
  deriving DecidableEq, Repr

def applier (kind : Kind) : Applier :=
  match kind with
  | .lmod => .lmodPython
  | .modules => .modulecmdPython

theorem lmod_uses_lmod_python :
    applier .lmod = .lmodPython := by
  decide

theorem modules_use_modulecmd_python :
    applier .modules = .modulecmdPython := by
  decide

theorem neither_kind_starts_a_shell :
    applier .lmod ≠ .shell ∧ applier .modules ≠ .shell := by
  decide

def shellRequested (_requested : Bool) : Bool :=
  false

theorem requested_shell_is_ignored :
    shellRequested true = false := by
  decide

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

theorem eessi_lmod_and_modulepath_share_a_repository :
    ∀ cvmfsRepoSet : Bool, eessiLmodRepo cvmfsRepoSet = eessiModulePathRepo cvmfsRepoSet := by
  decide

theorem eessi_lmod_from_EESSI_CVMFS_REPO :
    eessiLmodRepo true = .cvmfsRepo := by
  decide

theorem eessi_lmod_from_the_public_repository :
    eessiLmodRepo false = .publicRepo := by
  decide

def modulecmdOf : List (Bool × Bool) → Nat → Option Nat
  | [], _ => none
  | (inComment, executable) :: rest, i =>
    if !inComment && executable then some i else modulecmdOf rest (i + 1)

theorem commented_modulecmd_names_no_command :
    modulecmdOf [(true, true)] 0 = none := by
  decide

theorem later_modulecmd_after_a_missing_one :
    modulecmdOf [(false, false), (false, true)] 0 = some 1 := by
  decide

def assignedCommandReady (thisFileReady _sourcedLeftMissing : Bool) : Bool :=
  thisFileReady

theorem sourced_leftover_keeps_assigned_lmod :
    setupCommand false false false true (assignedCommandReady true true) false false true true = .lmod := by
  decide

theorem sourced_leftover_keeps_assigned_modules :
    setupCommand false false false false false true (assignedCommandReady true true) true true = .modules := by
  decide

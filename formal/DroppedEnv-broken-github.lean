inductive VarName where
  | pythonpath
  | pwd
  | oldpwd
  | githubToken
  | mysqlPwd
  deriving DecidableEq, Repr

inductive Mark where
  | plain
  | userinfo
  | ghp
  | ghs
  | ghu
  | ghr
  deriving DecidableEq, Repr

structure Val where
  mark : Mark
  body : Nat
  deriving DecidableEq, Repr

structure EnvVar where
  name : VarName
  val : Val
  deriving DecidableEq, Repr

def secretName (n : VarName) : Bool :=
  match n with
  | .githubToken => true
  | .mysqlPwd => true
  | _ => false

def secretValue (m : Mark) : Bool :=
  match m with
  | .plain => false
  | .ghs => false
  | _ => true

def isSecret (v : EnvVar) : Bool :=
  secretName v.name || secretValue v.val.mark

def dropSecrets (env : List EnvVar) : List Nat :=
  (env.filter isSecret).map (fun v => v.val.body)

def hides (secrets : List Nat) (v : EnvVar) : Bool :=
  secretName v.name || secretValue v.val.mark || secrets.contains v.val.body

def droppedValue (secrets : List Nat) (v : EnvVar) : Option Val :=
  if hides secrets v then none else some v.val

def diffBefore (secrets : List Nat) (v : EnvVar) : Option Val :=
  if hides secrets v then none else some v.val

def warnings (env : List EnvVar) : List (Option Val) :=
  env.map (droppedValue (dropSecrets env))

def sampleEnv : List EnvVar :=
  [⟨.pythonpath, ⟨.plain, 1⟩⟩, ⟨.githubToken, ⟨.plain, 2⟩⟩, ⟨.pwd, ⟨.plain, 2⟩⟩, ⟨.oldpwd, ⟨.ghs, 3⟩⟩]

theorem github_prefixes_mark_a_value :
    [Mark.ghs, .ghu, .ghr, .ghp, .plain].map secretValue = [true, true, true, true, false] ∧ droppedValue [] ⟨.pythonpath, ⟨.ghr, 1⟩⟩ = none := by
  decide

/-
  Data invariants for parse, listed and check in zig/site_approval.zig, loadText in zig/site.zig and approveSite, loadSiteText, runGates and cmdRun in zig/eb_pipeline.zig.
-/

inductive Body where
  | alpha
  | beta
  | gamma
  deriving DecidableEq, Repr

def digestOf (b : Body) : Nat :=
  match b with
  | .alpha => 11
  | .beta => 22
  | .gamma => 33

inductive Line where
  | entry (d : Nat)
  | skipped
  | malformed
  deriving DecidableEq, Repr

inductive Listing where
  | empty
  | onlyAlpha
  | alphaAndBeta
  | betaAndGamma
  | badAfterAlpha
  | badBeforeBeta
  deriving DecidableEq, Repr

def linesOf (l : Listing) : List Line :=
  match l with
  | .empty => [.skipped]
  | .onlyAlpha => [.entry 11]
  | .alphaAndBeta => [.skipped, .entry 11, .entry 22]
  | .betaAndGamma => [.entry 22, .skipped, .entry 33]
  | .badAfterAlpha => [.entry 11, .malformed]
  | .badBeforeBeta => [.malformed, .entry 22]

def parse : List Line → Option (List Nat)
  | [] => some []
  | .entry d :: rest => (parse rest).map (fun ds => d :: ds)
  | .skipped :: rest => parse rest
  | .malformed :: _ => none

def listed (approved : List Nat) (d : Nat) : Bool :=
  approved.contains d

inductive Outcome where
  | ran (gate plan : Body)
  | refused
  | usage
  deriving DecidableEq, Repr

def gateBytes (snap _disk : Body) : Body :=
  snap

def planBytes (snap _disk : Body) : Body :=
  snap

def runWith (l : Listing) (before after : Body) : Outcome :=
  match parse (linesOf l) with
  | none => .usage
  | some approved =>
    if listed approved (digestOf before) then .ran (gateBytes before after) (planBytes before after)
    else .refused

def runWithout (_l : Listing) (before _after : Body) : Outcome :=
  .ran before before

def cmdRun (enforced : Bool) (l : Listing) (before after : Body) : Outcome :=
  if enforced then runWith l before after else runWithout l before after

def started (o : Outcome) : Bool :=
  match o with
  | .ran _ _ => true
  | _ => false

def used (o : Outcome) : List Body :=
  match o with
  | .ran g p => [g, p]
  | _ => []

def approves (l : Listing) (b : Body) : Bool :=
  match l, b with
  | .onlyAlpha, .alpha => true
  | .alphaAndBeta, .alpha => true
  | .alphaAndBeta, .beta => true
  | .betaAndGamma, .beta => true
  | .betaAndGamma, .gamma => true
  | _, _ => false

def isMalformed (l : Listing) : Bool :=
  match l with
  | .badAfterAlpha => true
  | .badBeforeBeta => true
  | _ => false

instance {p : Body → Prop} [inst : DecidablePred p] : Decidable (∀ b : Body, p b) :=
  match inst .alpha, inst .beta, inst .gamma with
  | isFalse ha, _, _ => isFalse fun h => absurd (h .alpha) ha
  | _, isFalse hb, _ => isFalse fun h => absurd (h .beta) hb
  | _, _, isFalse hg => isFalse fun h => absurd (h .gamma) hg
  | isTrue ha, isTrue hb, isTrue hg => isTrue fun
    | .alpha => ha
    | .beta => hb
    | .gamma => hg

instance {p : Listing → Prop} [inst : DecidablePred p] : Decidable (∀ l : Listing, p l) :=
  match inst .empty, inst .onlyAlpha, inst .alphaAndBeta, inst .betaAndGamma, inst .badAfterAlpha, inst .badBeforeBeta with
  | isFalse h, _, _, _, _, _ => isFalse fun all => absurd (all .empty) h
  | _, isFalse h, _, _, _, _ => isFalse fun all => absurd (all .onlyAlpha) h
  | _, _, isFalse h, _, _, _ => isFalse fun all => absurd (all .alphaAndBeta) h
  | _, _, _, isFalse h, _, _ => isFalse fun all => absurd (all .betaAndGamma) h
  | _, _, _, _, isFalse h, _ => isFalse fun all => absurd (all .badAfterAlpha) h
  | _, _, _, _, _, isFalse h => isFalse fun all => absurd (all .badBeforeBeta) h
  | isTrue h0, isTrue h1, isTrue h2, isTrue h3, isTrue h4, isTrue h5 => isTrue fun
    | .empty => h0
    | .onlyAlpha => h1
    | .alphaAndBeta => h2
    | .betaAndGamma => h3
    | .badAfterAlpha => h4
    | .badBeforeBeta => h5

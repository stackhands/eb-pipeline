---- MODULE DroppedEnv ----
\* Models secretName, secretValue, dropSecrets and droppedValue in zig/env_diff.zig and cmdRunInner in zig/eb_pipeline.zig.
EXTENDS Naturals, Sequences

CONSTANTS TypeBroken, LeakSecret, HidePlain, ForgetEarly, MissGithub, MissMysql, HidePwd, WarnTwice

Names == {"pythonpath", "pwd", "token", "mysql_pwd"}
Values == {"a", "b", "ghs", "ghu", "ghr"}
Github == {"ghs", "ghu", "ghr"}
Vars == {[name |-> n, val |-> v] : n \in Names, v \in Values}

SecretName(n) ==
    \/ n = "token"
    \/ n = "mysql_pwd" /\ ~MissMysql
    \/ n = "pwd" /\ HidePwd

SecretValue(v) == v \in Github /\ ~MissGithub

Marked(e) == SecretName(e.name) \/ SecretValue(e.val)

VARIABLES stage, env, at, secrets, warned

vars == <<stage, env, at, secrets, warned>>

Init ==
    /\ stage = "start"
    /\ env \in {<<x, y>> : x \in Vars, y \in Vars}
    /\ at = 1
    /\ secrets = {}
    /\ warned = <<>>

Collect ==
    /\ stage = "start"
    /\ stage' = IF TypeBroken THEN "lost" ELSE "drop"
    /\ secrets' = IF ForgetEarly THEN {} ELSE {env[i].val : i \in {j \in 1..2 : Marked(env[j])}}
    /\ UNCHANGED <<env, at, warned>>

Hides(e) ==
    \/ HidePlain
    \/ ~LeakSecret /\ (Marked(e) \/ e.val \in secrets)

Shown(e) == IF Hides(e) THEN "withheld" ELSE e.val

Drop ==
    /\ stage = "drop"
    /\ at <= 2
    /\ warned' = IF WarnTwice THEN warned \o <<Shown(env[at]), Shown(env[at])>> ELSE Append(warned, Shown(env[at]))
    /\ secrets' = IF ForgetEarly /\ Marked(env[at]) THEN secrets \cup {env[at].val} ELSE secrets
    /\ at' = at + 1
    /\ UNCHANGED <<stage, env>>

Finish ==
    /\ stage = "drop"
    /\ at > 2
    /\ stage' = "done"
    /\ UNCHANGED <<env, at, secrets, warned>>

Done ==
    /\ stage = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Collect \/ Drop \/ Finish \/ Done]_vars

TypeOK ==
    /\ stage \in {"start", "drop", "done"}
    /\ Len(env) = 2
    /\ \A i \in 1..2 : env[i] \in Vars
    /\ at \in 1..3
    /\ secrets \subseteq Values
    /\ \A i \in 1..Len(warned) : warned[i] \in Values \cup {"withheld"}

Dropped == 1..(at - 1)

IsSecret(e) == e.name \in {"token", "mysql_pwd"} \/ e.val \in Github

IsCopy(e) == ~IsSecret(e) /\ \E j \in 1..2 : IsSecret(env[j]) /\ env[j].val = e.val

SecretDroppedWithheld ==
    \A i \in Dropped : env[i].name = "token" => warned[i] = "withheld"

PlainDroppedPrinted ==
    \A i \in Dropped : (~IsSecret(env[i]) /\ ~IsCopy(env[i])) => warned[i] = env[i].val

CopyOfSecretWithheld ==
    \A i \in Dropped : IsCopy(env[i]) => warned[i] = "withheld"

GithubPrefixWithheld ==
    \A i \in Dropped : env[i].val \in Github => warned[i] = "withheld"

MysqlPwdWithheld ==
    \A i \in Dropped : env[i].name = "mysql_pwd" => warned[i] = "withheld"

PwdStaysPlain ==
    \A i \in Dropped : (env[i].name = "pwd" /\ env[i].val \notin Github /\ ~IsCopy(env[i])) => warned[i] = env[i].val

OneWarningPerDrop == Len(warned) = at - 1
====

---- MODULE EnvDiff ----
\* Models secretName, hasUserinfo, diff, setDiff, record and writeJson in zig/env_diff.zig, runResultToJson in zig/run.zig and cmdRun in zig/eb_pipeline.zig.
EXTENDS Naturals, Sequences

CONSTANTS DropChanged, KeepUnchanged, SwapValues, LeakSecret, PlainDiff, AllowAny, TypeBroken, MissSegment, MatchInside, EndAuthorityEarly, LeakUserinfo

VARIABLES envDiff, hasResult, dryRun, start, site, phase, stage, recorded, siteOut, phaseOut

vars == <<envDiff, hasResult, dryRun, start, site, phase, stage, recorded, siteOut, phaseOut>>

Names == {"plain", "secret"}
SecretValues == {"none", "a", "b"}
Values == SecretValues \cup {"url"}
Env == [Names -> Values]
StartEnv == {[plain |-> p, secret |-> s] : p \in Values, s \in SecretValues}
Shown == Values \cup {"withheld"}
Entry == [name : Names, before : Shown, after : Shown]

Changed(x, y) == {n \in Names : x[n] # y[n]}

Listed(x, y) ==
    IF DropChanged THEN {}
    ELSE IF KeepUnchanged THEN Names
    ELSE Changed(x, y)

MarkedSegments == {"token", "dbpassword", "apikey"}
SecretSegments ==
    IF MissSegment THEN {"pass", "key"}
    ELSE IF MatchInside THEN {"pass", "key", "auth", "author"}
    ELSE {"pass", "key", "auth"}
OrdinaryNames == {<<"ssh", "auth", "sock">>, <<"git", "config", "key", "0">>}

Has(segs, words) == \E i \in 1..Len(segs) : segs[i] \in words

SecretName(segs) ==
    Has(segs, MarkedSegments) \/ (segs \notin OrdinaryNames /\ Has(segs, SecretSegments))

SegmentsOf(n) == IF n = "secret" THEN <<"api", "key">> ELSE <<"git", "author", "name">>

SecretSamples ==
    {<<"db", "pass">>, <<"api", "key">>, <<"basic", "auth">>, <<"key">>, <<"dbpassword">>, <<"apikey">>,
     <<"ssh", "auth", "sock", "key">>, <<"git", "config", "key", "token">>}
PlainSamples ==
    {<<"git", "author", "name">>, <<"ssh", "askpass">>, <<"keyboard">>,
     <<"ssh", "auth", "sock">>, <<"git", "config", "key", "0">>}

AuthorityEnds ==
    IF EndAuthorityEarly
    THEN {"/", "?", "#"}
    ELSE {}

SchemeAt(s, i) ==
    /\ i + 2 <= Len(s)
    /\ s[i] = ":"
    /\ s[i + 1] = "/"
    /\ s[i + 2] = "/"

UserAt(s, i, j) ==
    /\ s[j] = "@"
    /\ \A k \in (i + 3)..(j - 1) : s[k] \notin AuthorityEnds

HasUserinfo(s) ==
    \E i \in 1..Len(s) : SchemeAt(s, i) /\ \E j \in (i + 3)..Len(s) : UserAt(s, i, j)

UserUrl(c) == <<"x", ":", "/", "/", "x", c, "@", "x", "/", "x">>

InsideChars == {"x", ":", "'", "\"", " ", "\t", "\n", "\r", "<"}
DelimChars == {"/", "?", "#"}

CharsOf(v) ==
    CASE v = "url" -> UserUrl("?")
      [] v = "b" -> <<"x", "@", "x", ":", "/", "/", "x">>
      [] OTHER -> <<"x">>

Withheld(n, b, a) ==
    \/ SecretName(SegmentsOf(n)) /\ ~LeakSecret
    \/ (HasUserinfo(CharsOf(b)) \/ HasUserinfo(CharsOf(a))) /\ ~LeakUserinfo

Show(n, b, a, v) == IF Withheld(n, b, a) THEN "withheld" ELSE v

Diff(x, y) ==
    {[name |-> n,
      before |-> Show(n, x[n], y[n], IF SwapValues THEN y[n] ELSE x[n]),
      after |-> Show(n, x[n], y[n], IF SwapValues THEN x[n] ELSE y[n])] : n \in Listed(x, y)}

Allowed == ~envDiff \/ (hasResult /\ ~dryRun)

Init ==
    /\ envDiff \in BOOLEAN
    /\ hasResult \in BOOLEAN
    /\ dryRun \in BOOLEAN
    /\ start \in StartEnv
    /\ site \in StartEnv
    /\ phase \in StartEnv
    /\ stage = "start"
    /\ recorded = FALSE
    /\ siteOut = {}
    /\ phaseOut = {}

Refuse ==
    /\ stage = "start"
    /\ ~Allowed /\ ~AllowAny
    /\ stage' = "usage"
    /\ UNCHANGED <<envDiff, hasResult, dryRun, start, site, phase, recorded, siteOut, phaseOut>>

ApplySite ==
    /\ stage = "start"
    /\ Allowed \/ AllowAny
    /\ stage' = "site"
    /\ siteOut' = IF envDiff \/ PlainDiff THEN Diff(start, site) ELSE {}
    /\ UNCHANGED <<envDiff, hasResult, dryRun, start, site, phase, recorded, phaseOut>>

ApplyPhase ==
    /\ stage = "site"
    /\ stage' = "phase"
    /\ phaseOut' = IF envDiff \/ PlainDiff THEN Diff(site, phase) ELSE {}
    /\ UNCHANGED <<envDiff, hasResult, dryRun, start, site, phase, recorded, siteOut>>

WriteResult ==
    /\ stage = "phase"
    /\ stage' = "written"
    /\ recorded' = (envDiff \/ PlainDiff)
    /\ siteOut' = IF TypeBroken THEN {[name |-> "other", before |-> "a", after |-> "b"]} ELSE siteOut
    /\ UNCHANGED <<envDiff, hasResult, dryRun, start, site, phase, phaseOut>>

Done ==
    /\ stage \in {"usage", "written"}
    /\ UNCHANGED vars

Spec == Init /\ [][Refuse \/ ApplySite \/ ApplyPhase \/ WriteResult \/ Done]_vars

TypeOK ==
    /\ envDiff \in BOOLEAN
    /\ hasResult \in BOOLEAN
    /\ dryRun \in BOOLEAN
    /\ start \in Env
    /\ site \in Env
    /\ phase \in Env
    /\ stage \in {"start", "usage", "site", "phase", "written"}
    /\ recorded \in BOOLEAN
    /\ siteOut \subseteq Entry
    /\ phaseOut \subseteq Entry

Recording == stage = "written" /\ envDiff

ListedNames(out) == {e.name : e \in out}

ChangedNamesAreListed ==
    Recording =>
        /\ Changed(start, site) \subseteq ListedNames(siteOut)
        /\ Changed(site, phase) \subseteq ListedNames(phaseOut)

UnchangedNamesAreAbsent ==
    Recording =>
        /\ ListedNames(siteOut) \subseteq Changed(start, site)
        /\ ListedNames(phaseOut) \subseteq Changed(site, phase)

CarriesUrl(b, a) == "url" \in {b, a}

PlainValuesKept ==
    Recording =>
        /\ \A e \in siteOut : (e.name = "plain" /\ ~CarriesUrl(start.plain, site.plain)) => (e.before = start.plain /\ e.after = site.plain)
        /\ \A e \in phaseOut : (e.name = "plain" /\ ~CarriesUrl(site.plain, phase.plain)) => (e.before = site.plain /\ e.after = phase.plain)

SecretsWithheld ==
    \A e \in (siteOut \cup phaseOut) : e.name = "secret" => (e.before = "withheld" /\ e.after = "withheld")

PlainResultHasNoDiff ==
    ~envDiff => (~recorded /\ siteOut = {} /\ phaseOut = {})

NeedsLiveResult ==
    (envDiff /\ (~hasResult \/ dryRun)) => stage \in {"start", "usage"}

SecretSegmentsWithhold ==
    stage = "written" => \A segs \in SecretSamples : SecretName(segs)

LongerSegmentsKeep ==
    stage = "written" => \A segs \in PlainSamples : ~SecretName(segs)

UrlEntryHidden(out, x, y) ==
    \A e \in out : (e.name = "plain" /\ CarriesUrl(x.plain, y.plain)) => (e.before = "withheld" /\ e.after = "withheld")

UserinfoWithheld ==
    /\ UrlEntryHidden(siteOut, start, site)
    /\ UrlEntryHidden(phaseOut, site, phase)
    /\ stage = "written" =>
        /\ \A c \in InsideChars : HasUserinfo(UserUrl(c))
        /\ \A c \in DelimChars : HasUserinfo(UserUrl(c))
        /\ HasUserinfo(UserUrl("/") \o UserUrl("'"))
        /\ ~HasUserinfo(<<"x", "@", "x">>)
        /\ ~HasUserinfo(<<"x", "@", "x", ":", "/", "/", "x">>)
====

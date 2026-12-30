---- MODULE ElfCheck ----
\* Models interpreterAllowed, libraryAllowed and inspect in zig/elf_check.zig.
EXTENDS Naturals, Sequences

CONSTANTS AcceptForeignInterp, RefuseEessiInterp, AcceptForeignLib, RefuseOrigin, AcceptSibling, AcceptMalformed, RefusePlain, TypeBroken

VARIABLES files, next, verdicts

vars == <<files, next, verdicts>>

Places == {"eessi", "install", "origin", "foreign", "sibling"}
Kinds == {"plain", "malformed", "elf"}

File(k, i, l) == [kind |-> k, interp |-> i, lib |-> l]

Universe == {
    File("plain", "none", "none"),
    File("malformed", "none", "none"),
    File("elf", "eessi", "eessi"),
    File("elf", "eessi", "origin"),
    File("elf", "install", "install"),
    File("elf", "foreign", "eessi"),
    File("elf", "eessi", "foreign"),
    File("elf", "sibling", "none"),
    File("elf", "none", "sibling"),
    File("elf", "none", "none")
}

InterpreterOk(p) ==
    CASE p = "eessi" -> ~RefuseEessiInterp
      [] p = "install" -> TRUE
      [] p = "foreign" -> AcceptForeignInterp
      [] p = "sibling" -> AcceptSibling
      [] OTHER -> FALSE

LibraryOk(p) ==
    CASE p = "origin" -> ~RefuseOrigin
      [] p = "foreign" -> AcceptForeignLib
      [] OTHER -> InterpreterOk(p)

Inspect(f) ==
    CASE f.kind = "plain" -> ~RefusePlain
      [] f.kind = "malformed" -> AcceptMalformed
      [] OTHER ->
            /\ (f.interp = "none" \/ InterpreterOk(f.interp))
            /\ (f.lib = "none" \/ LibraryOk(f.lib))

Init ==
    /\ files \in {<<a, b>> : a \in Universe, b \in Universe}
    /\ next = 1
    /\ verdicts = <<>>

Step ==
    /\ next <= Len(files)
    /\ verdicts' = Append(verdicts, Inspect(files[next]))
    /\ next' = IF TypeBroken /\ next = 1 THEN Len(files) + 2 ELSE next + 1
    /\ UNCHANGED files

Done ==
    /\ next > Len(files)
    /\ UNCHANGED vars

Spec == Init /\ [][Step \/ Done]_vars

TypeOK ==
    /\ next \in 1..(Len(files) + 1)
    /\ Len(verdicts) = next - 1
    /\ \A i \in 1..Len(verdicts) : verdicts[i] \in BOOLEAN

Decided(i) == i <= Len(verdicts)

PlainFileIsIgnored ==
    \A i \in 1..Len(files) : (Decided(i) /\ files[i].kind = "plain") => verdicts[i] = TRUE

MalformedElfIsRefused ==
    \A i \in 1..Len(files) : (Decided(i) /\ files[i].kind = "malformed") => verdicts[i] = FALSE

ForeignInterpreterIsRefused ==
    \A i \in 1..Len(files) : (Decided(i) /\ files[i].kind = "elf" /\ files[i].interp = "foreign") => verdicts[i] = FALSE

EessiInterpreterIsAccepted ==
    \A i \in 1..Len(files) :
        (Decided(i) /\ files[i].kind = "elf" /\ files[i].interp = "eessi" /\ files[i].lib \in {"eessi", "install", "origin", "none"})
            => verdicts[i] = TRUE

ForeignLibraryIsRefused ==
    \A i \in 1..Len(files) : (Decided(i) /\ files[i].kind = "elf" /\ files[i].lib = "foreign") => verdicts[i] = FALSE

OriginLibraryIsAccepted ==
    \A i \in 1..Len(files) :
        (Decided(i) /\ files[i].kind = "elf" /\ files[i].lib = "origin" /\ files[i].interp \in {"eessi", "install", "none"})
            => verdicts[i] = TRUE

SiblingPrefixIsRefused ==
    \A i \in 1..Len(files) :
        (Decided(i) /\ files[i].kind = "elf" /\ (files[i].interp = "sibling" \/ files[i].lib = "sibling"))
            => verdicts[i] = FALSE
====

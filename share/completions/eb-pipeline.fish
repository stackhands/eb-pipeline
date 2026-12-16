# Print an optspec for argparse to handle cmd's options that are independent of any subcommand.
function __fish_eb_pipeline_global_optspecs
    string join \n h/help V/version
end

function __fish_eb_pipeline_needs_command
    # Figure out if the current invocation already has a command.
    set -l cmd (commandline -opc)
    set -e cmd[1]
    argparse -s (__fish_eb_pipeline_global_optspecs) -- $cmd 2>/dev/null
    or return
    if set -q argv[1]
        # Also print the command, so this can be used to figure out what it is.
        echo $argv[1]
        return 1
    end
    return 0
end

function __fish_eb_pipeline_using_subcommand
    set -l cmd (__fish_eb_pipeline_needs_command)
    test -z "$cmd"
    and return 1
    contains -- $cmd[1] $argv
end

complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s h -l help -d 'Print help (see more with \'--help\')'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s V -l version -d 'Print version'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "check" -d 'Parse and validate a site file'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "schema" -d 'Print the site file reference: every key, type, default and meaning'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "init" -d 'Write a starter site file from a built-in template'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "explain" -d 'Print the resolved configuration of one or all targets'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "targets" -d 'Print the target names in file order, for a CI matrix or a shell loop'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "status" -d 'Print the last runs under the log root, newest first, from their summaries'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "metrics" -d 'Print Prometheus text, or a short JSON status, for one result file'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "plan" -d 'Compute phases, launch lines, environments and tool calls without executing'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "run" -d 'Execute the plan\'s phases as subprocesses'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "verify" -d 'Recompute the input record and check its inclusion proof'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "watch" -d 'Rebuild the recorded installs an EESSI change reaches, in dependency order'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "audit" -d 'Run eb-stack vulnerability checks and collect rebuild lists'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "closure" -d 'Publish or verify signed relocatable software closures via eb-local and eb-stack ledger'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "install" -d 'Install the release binaries the site file pins, or verify them'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "completions" -d 'Generate shell completion scripts from the clap command definition'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "man" -d 'Generate a section 1 man page from the clap command definition'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "anchor-hold" -d 'The admission anchor\'s batch program: waits until the job is cancelled. `run` writes it as the `#!` line of the anchor\'s script'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "exec" -d 'The steps a planned command runs on its node before the command itself; eb-pipeline writes these into the commands it plans'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "run-batch" -d 'Execute a grouped prelude batch spec inside a single scheduler allocation'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l lists-dir -d 'Directory that must hold every build list a target names' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l list -d 'Build list or easystack to pass to requested eb-stack checks' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l target -d 'Limit target-dependent settings to this target' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l stack-checks -d 'Comma-separated eb-stack checks to run before any allocation' -r -f -a "files\t'`stack files`, with robot trees, the easyconfig repository and source paths'
arch\t'`stack arch`, with each selected target\'s `cpu_target` as `--arch`'
cuda-cc\t'`stack cuda-cc`, with the robot trees. `eb-stack` checks its accelerator targets'
generation\t'`stack generation` on the easystack'
provided\t'`stack provided` on a plain build list, with `[sbom].lock` as `--baseline-lock`'
known-failures\t'`stack known-failures`, with robot trees and each selected `cpu_target`'
buildenv\t'`stack buildenv` on a plain build list, failing while a toolchain of the list has no `buildenv` line'"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l easyconfigs-repo -d 'easybuild-easyconfigs checkout for `from-commit` pins' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l easyblocks-repo -d 'easybuild-easyblocks checkout for `include-easyblocks-from-commit`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l easybuild-version -d 'EasyBuild release `X.Y.Z`. Overrides `eb-X.Y.Z` in the list file name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l gap-out -d 'Write eb-stack\'s gap report files into this directory. Needs `--site`; with only `--check-from-commit` it has no effect' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l generation -d 'Toolchain generation passed to `eb-stack stack gap`. Needs `--site`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l installed -d 'Check what is installed under these software trees, or under licences.audit_roots when none is named, against [licences]: the group and others\' permissions of each version directory, the licence check in the binaries of an exempt version, and closed build logs. Exits 1 on a problem. Needs `--site`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l probe-tools -d 'Run each needed tool\'s `--version` and enforce min_version. On a `local` site, also warn when this host lacks `eb` or the module tool EasyBuild uses. Needs `--site`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l check-from-commit -d 'Ask `eb-stack stack from-commit` whether pins are already in the EasyBuild release tag'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l shadow -d 'Also write `stack shadow` JavaScript Object Notation (JSON) output to `DIR/shadow.json`. Needs `--site`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l licences -d 'Check every easyconfig of a licensed package in filesystems.configs_repo against [licences]: below its threshold it needs a group, at or above it the recipe or a patch it applies carries the licence key check. Exits 1 on a problem. Needs `--site`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l built-sources -d 'Rebuild each [[built_sources]] tarball from HEAD of filesystems.configs_repo and compare it with the committed tarball and the SHA-256 its recipes declare. Exits 1 on drift. Needs `--site`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -l write-built-sources -d 'Write each [[built_sources]] tarball as HEAD\'s content archives, and name the recipes whose declared SHA-256 is to change'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand check" -s h -l help -d 'Print help (see more with \'--help\')'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand schema" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand init" -l template -d 'Template name; `--list` prints the names' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand init" -l out -d 'Write here; absent or `-` prints on stdout. An existing file is refused' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand init" -l list -d 'Print the template names and summaries'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand init" -l hints -d 'After writing a file, print next steps on stderr (also when `EB_PIPELINE_INIT_HINTS=1`)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand init" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand explain" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand explain" -l target -d 'Target name; all targets when absent' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand explain" -l build-type -d 'Apply this build type\'s overrides' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand explain" -l format -d 'Output format' -r -f -a "toml\t''
json\t''"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand explain" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand targets" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand targets" -l format -d '`text`: one name per line; `json`: a JSON array on one line' -r -f -a "text\t''
json\t''"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand targets" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -l target -d 'Only the runs of this target, with only its entry' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -l last -d 'How many runs' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -l format -d '`text`: a line per run and per target; `json`: one JSON document' -r -f -a "text\t''
json\t''"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -l problems-only -d 'Keep only nonzero runs and runs without a readable summary'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand status" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand metrics" -l result -d 'Result file written by `run --result`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand metrics" -l format -d '`prometheus`, the default, or `json`' -r -f -a "prometheus\t''
json\t''"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand metrics" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l list -d 'Build list file: one `Name-version-toolchain.eb [eb options]` per line, or an EasyBuild easystack, a `.yml` or `.yaml` file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l package-plan -d 'Directory written by `eb-stack package plan`; builds its emitted recipes' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l build-type -d 'Build type name (selects per-build-type overrides)' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l run-id -d 'Run label recorded in the result and passed to tools; a staged rebuild line passes `<run-id>-<easyconfig stem>`. Default: the log stamp for `run`, `<run-id>` for `plan`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l log-stamp -d 'Timestamp directory under the log root: a UTC time as `YYYYMMDD_HHMMSS`, the name `eb-keep-logs rotate` ages. Default: the current UTC time, taken once per run; `<log-stamp>` for `plan`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l offline-bundle -d 'Build a checksum-indexed bundle of prefetched and configured assets' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l force -d 'Add `-f` to each line that starts with this easyconfig file name; `run` builds a copy of the list. Repeat for more names' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l out -d 'Write the plan JSON here; `-` or absent prints it on stdout' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l shard-plan -d 'Directory written by `stack shard`; expands its units and build lines' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l verify-package-plan -d 'Run ecosystem-native checks after a package-plan build'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -l require-offline -d 'Run phases after source prefetch through sources.offline_wrapper'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand plan" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l list -d 'Build list file: one `Name-version-toolchain.eb [eb options]` per line, or an EasyBuild easystack, a `.yml` or `.yaml` file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l package-plan -d 'Directory written by `eb-stack package plan`; builds its emitted recipes' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l build-type -d 'Build type name (selects per-build-type overrides)' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l run-id -d 'Run label recorded in the result and passed to tools; a staged rebuild line passes `<run-id>-<easyconfig stem>`. Default: the log stamp for `run`, `<run-id>` for `plan`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l log-stamp -d 'Timestamp directory under the log root: a UTC time as `YYYYMMDD_HHMMSS`, the name `eb-keep-logs rotate` ages. Default: the current UTC time, taken once per run; `<log-stamp>` for `plan`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l offline-bundle -d 'Build a checksum-indexed bundle of prefetched and configured assets' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l force -d 'Add `-f` to each line that starts with this easyconfig file name; `run` builds a copy of the list. Repeat for more names' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l result -d 'Write the result JSON here' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l plan-out -d 'Write the plan computed by this run before starting any phase command' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l metrics-file -d 'Atomically write Prometheus metrics here when the run ends' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l shard-plan -d 'Directory written by `stack shard`; reuse its units without replanning' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l node -d 'Node size for `--oom-preflight`, as `CORES:MEMORY_MIB[:TARGET]`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l summary -d 'Append one row per line of the result to this file, as `EASYCONFIG STATUS[: note]`, whatever the run\'s status; nothing when the run wrote no result' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l resume-result -d 'Continue from this result when its input digest still matches. Needs `[resume] enabled`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l verify-package-plan -d 'Run ecosystem-native checks after a package-plan build'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l require-offline -d 'Run phases after source prefetch through sources.offline_wrapper'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l dry-run -d 'Print the commands that would run and start nothing'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l oom-preflight -d 'Ask `eb-stack stack oom` whether any planned package exceeds this node'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l verify-install -d 'Before anything starts, check what `install --verify` checks: every installed program has its pinned SHA-256'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l check-licences -d 'Before anything starts, run the checks of `check --licences`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -l check-built-sources -d 'Before anything starts, run the checks of `check --built-sources`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run" -s h -l help -d 'Print help (see more with \'--help\')'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l list -d 'Build list file, or an EasyBuild easystack' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l build-type -d 'Build type name: the site file is read as `plan` read it, with `[build_types.NAME]` applied' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l from -d 'Plan or result JSON that holds `input_attestation`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -l recorded-list -d 'Read the list path recorded in the plan or result'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand verify" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l build-type -d 'Build type of the rebuild (selects per-build-type overrides)' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l run-id -d 'Run label of the rebuild. Default: the log stamp' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l log-stamp -d 'Timestamp directory of the rebuild under the log root, as for `run`. Default: the current UTC time' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l plan-out -d 'Write the plan JSON here' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l result -d 'Write the rebuild\'s result JSON here' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l dry-run -d 'Print the plan and rebuild nothing'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -l adopt -d 'Record every install in the target\'s module tree against the EESSI loaded now, in place of the record, and rebuild nothing'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand watch" -s h -l help -d 'Print help (see more with \'--help\')'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l findings -d 'Vulnerability scanner CSV for `eb-stack rebuild-set --findings`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l cve -d 'CVE id to audit. Repeat for multiple advisories' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l out-dir -d 'Output directory for audit artifacts and copied rebuild lists' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -l strict -d 'Exit non-zero when eb-stack reports backport items'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand audit" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and not __fish_seen_subcommand_from publish verify help" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and not __fish_seen_subcommand_from publish verify help" -f -a "publish" -d 'Export, optionally sign, and record a software closure in the stack ledger'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and not __fish_seen_subcommand_from publish verify help" -f -a "verify" -d 'Verify a closure archive against configured OpenSSH signers and ledger public key'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and not __fish_seen_subcommand_from publish verify help" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l target -d 'Optional target name from [[targets]]' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -s o -l out -d 'Output archive path (.tar.zst, .tar.gz, or .tar)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l prefix -d 'Override EB_LOCAL_PREFIX for the export' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l cpu-target -d 'CPU microarchitecture target passed to `eb-local closure export --target`' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l have -d 'Recipient inventory JSON passed to `eb-local closure export --have`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l format -d 'Archive format override: tar.zst, tar.gz, or tar' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l sign-key -d 'OpenSSH Ed25519 private key override passed to `eb-local closure export --sign`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l grant -d 'Signed restricted-export grant passed to `eb-local closure export --grant`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l include-sources -d 'Include cached EasyBuild sources in the archive'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l include-logs -d 'Include secret-scrubbed EasyBuild build logs in the archive'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -l json -d 'Print the publish receipt as JSON on stdout'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from publish" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l sig -d 'Detached OpenSSH SSHSIG file (defaults to <archive>.sig when present)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l allowed-signers -d 'OpenSSH allowed_signers file (overrides [closure].allowed_signers)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l ledger-proof -d 'Detached eb-stack ledger proof JSON (defaults to <archive>.ledger-proof.json when present)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l ledger-pubkey -d 'Ed25519 ledger public key file (overrides [closure].ledger_pubkey)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -l json -d 'Emit `eb-local closure verify --json` output on stdout'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from verify" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from help" -f -a "publish" -d 'Export, optionally sign, and record a software closure in the stack ledger'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from help" -f -a "verify" -d 'Verify a closure archive against configured OpenSSH signers and ledger public key'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand closure; and __fish_seen_subcommand_from help" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand install" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand install" -l tool -d 'Only this tool of `[[install.tools]]`; repeat for more. Default: every tool' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand install" -l verify -d 'Download and write nothing: exit 0 when every installed program has its pinned SHA-256, 1 otherwise'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand install" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand completions" -l shell -d 'Target shell' -r -f -a "bash\t''
zsh\t''
fish\t''"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand completions" -l out-dir -d 'Output directory' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand completions" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand man" -l out-dir -d 'Output directory' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand man" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand anchor-hold" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "rebuild" -d 'A staged rebuild when this node has the line\'s module file, else plain eb'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "job-dir" -d 'Resolve and check the job\'s directory, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "commit-pins" -d 'Give a bare easybuild-easyconfigs repository the commits a list\'s `--from-commit` lines pin, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "shard-paths" -d 'Add the installed module trees and robot paths of this environment to a `stack shard` command, then run it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "licence-apply" -d 'Apply the site\'s licence permissions to what one line installed'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "cache" -d 'Run a target\'s `[caches] command` as `run` runs it after a clean build: in the target\'s cache allocation, with its module wrapper and environment. A site with caches off, or a target with no cache entry, exits 0'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "modules" -d 'Load the site\'s modules through Lmod, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "log-dir" -d 'Create DIR and print its physical path as this node resolves it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "clear-locks" -d 'Remove $EASYBUILD_INSTALLPATH_SOFTWARE/.locks, the EasyBuild installation locks an earlier run left'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "clean-trees" -d 'Empty $EASYBUILD_INSTALLPATH_MODULES and $EASYBUILD_INSTALLPATH_SOFTWARE before a regression build; dot-entries stay'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "kvm" -d 'Run one job script in a disposable KVM guest as this user'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "guest-job" -d 'Run a guest job spec (JSON): its checks, directories and working directory, then its program in place of this process'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "staged-prepare" -d 'eb-staged-rebuild\'s preparation program: with `--gid`, the staged trees and prepared module files of CONTEXT get the group and lose every permission of others before the swap'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "update-checkout" -d 'Move a checkout to its remote branch with `git fetch origin` and `git reset --keep @{upstream}`, then set the permissions MODES names on its top-level entries, without following a link'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "force-flags" -d 'Name the lines of LIST that force a reinstall (`-f`, `--force`) with the commit and author `git blame` records for each; with `--sendmail`, remind each author to remove the flag once the install is done'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "guest-home" -d 'Check the private home the host selected for a guest job and record the check in VERIFIED (status 120 when it does not hold)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "receipt" -d 'The admission receipt of a guest phase: `freeze RECEIPT CONTEXT`, `check|verify RECEIPT CMDLINE CONTEXT`, or `check-running RECEIPT CMDLINE CONTEXT LIST FOOTPRINT ARGV...` (status 2 on a refusal)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "cache-finalize" -d 'Run a site\'s cache finaliser as `[caches] finalize` describes it: modules through Lmod, then the pinned configuration\'s private copy'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "env-dump" -d 'Write the environment to FILE, NUL-separated'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "capture" -d 'Run the command with its standard output in FILE'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and not __fish_seen_subcommand_from rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from rebuild" -l module -d 'The module file without `.lua`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from rebuild" -l mode-file -d 'File that gets `staged` or `plain`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from rebuild" -l staged -d 'How many words after `--` are the eb-staged-rebuild command; the rest is plain eb' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from rebuild" -l roots-from-env -d '`--module` is `Name/version`, and the software and module trees are the ones EasyBuild installs into once the modules are loaded: EASYBUILD_INSTALLPATH_SOFTWARE and _MODULES, else `software` and `modules` under EASYBUILD_INSTALLPATH'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from rebuild" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from job-dir" -l resume -d 'Use a workspace of its own for a requeued job'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from job-dir" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l git -d 'The git program, by absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l repo -d 'The bare repository' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l url -d 'Where to clone it from, and fetch a commit from first' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l fallback-url -d 'Where to fetch a commit from that `--url` does not have' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l branch -d 'The branch a new clone takes' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -l list -d 'The build list' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from commit-pins" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from shard-paths" -l modulepath-match -d 'Pattern for the MODULEPATH entries that are installed trees' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from shard-paths" -l module-dir -d 'Installed module tree, with `${NAME}` taken from the environment' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from shard-paths" -l robot-paths -d 'Add the robot paths `eb --show-config` gives as `--easyconfigs`'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from shard-paths" -l build-robot-paths -d 'Add them as `--build-robot-path` too'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from shard-paths" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l easyconfig -d 'The easyconfig as the line names it' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l recipe -d 'The easyconfig `eb` ran, when it is a file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l status -d 'The line\'s build status' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l line-option -d 'An option of the line `eb` ran' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l log-dir -d 'The line\'s log directory' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l stem -d 'The line\'s log stem' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l licensed -d 'A licensed package' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l group -d 'NAME=GROUP:GID of a package with a group' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l below -d 'NAME=VERSION, the version from which NAME enforces its own licence' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -l robot-paths-from-eb -d 'Look the recipe up on the robot paths `eb --show-config` gives'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from licence-apply" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -l site -d 'Site file' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -l target -d 'Target name' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -l build-type -d 'Apply this build type\'s overrides' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -l run-id -d 'Run id the command sees as EB_PIPELINE_RUN_ID' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -l log -d 'File the command\'s output goes to' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from modules" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from log-dir" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from clear-locks" -l site-prefix -d 'The target\'s site prefix: also remove the `*.lock` entries of the software trees under PREFIX/versions/*/software/linux' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from clear-locks" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from clean-trees" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l runtime-root -d 'Pinned QEMU helper directory (KB_RUNTIME_ROOT when absent)' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l receipt-digest -d 'SHA-256 of the admitted context receipt, lowercase hex' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l root -d 'Guest root filesystem, exported read-only' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l ro -d 'Extra read-only share at the same absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l rw -d 'Writable share at the same absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l cpus -d 'vCPUs' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l mem -d 'Guest RAM, MiB' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l cpu -d 'QEMU -cpu string; must contain ,enforce (KB_CPU, else the Ice Lake candidate)' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l home -d 'HOME inside the guest; the first --rw share when absent' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l cwd -d 'Working directory inside the guest; HOME when absent' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l logdir -d 'Host directory for console.log, status and the virtiofsd logs' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l timeout -d 'Stop the guest after SEC seconds' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l site-arch -d 'The site architecture root, kb.arch; a physical directory' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l identity -d 'The guest\'s identity files, kb.identity' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l kvm-device -d 'The KVM device' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l guest-init -d 'A static eb-pipeline that becomes the guest\'s PID 1; the job is then a guest job spec (JSON) and no shell runs in the guest' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l guest-link -d 'A link in the guest\'s view directory, LINK=TARGET (with --guest-init)' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -l shell -d 'Debug: an interactive guest shell instead of the job'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from kvm" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from guest-job" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from staged-prepare" -l gid -d 'The numeric group of the line\'s licence; none changes nothing' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from staged-prepare" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from update-checkout" -l git -d 'git, by absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from update-checkout" -l repo -d 'The checkout, by absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from update-checkout" -l branch -d 'The branch to check out first' -r
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from update-checkout" -l modes -d 'The permission pass that follows the update' -r -f -a "easyconfigs\t'One-letter directories readable by all, the rest closed to group and others'
easyblocks\t'Each top-level entry readable by group and others'"
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from update-checkout" -s h -l help -d 'Print help (see more with \'--help\')'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from force-flags" -l git -d 'git, by absolute path' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from force-flags" -l sendmail -d 'sendmail, by absolute path; without it nothing is sent' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from force-flags" -l repo -d 'The checkout that holds LIST' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from force-flags" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from guest-home" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from receipt" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from cache-finalize" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from env-dump" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from capture" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "rebuild" -d 'A staged rebuild when this node has the line\'s module file, else plain eb'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "job-dir" -d 'Resolve and check the job\'s directory, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "commit-pins" -d 'Give a bare easybuild-easyconfigs repository the commits a list\'s `--from-commit` lines pin, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "shard-paths" -d 'Add the installed module trees and robot paths of this environment to a `stack shard` command, then run it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "licence-apply" -d 'Apply the site\'s licence permissions to what one line installed'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "cache" -d 'Run a target\'s `[caches] command` as `run` runs it after a clean build: in the target\'s cache allocation, with its module wrapper and environment. A site with caches off, or a target with no cache entry, exits 0'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "modules" -d 'Load the site\'s modules through Lmod, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "log-dir" -d 'Create DIR and print its physical path as this node resolves it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "clear-locks" -d 'Remove $EASYBUILD_INSTALLPATH_SOFTWARE/.locks, the EasyBuild installation locks an earlier run left'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "clean-trees" -d 'Empty $EASYBUILD_INSTALLPATH_MODULES and $EASYBUILD_INSTALLPATH_SOFTWARE before a regression build; dot-entries stay'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "kvm" -d 'Run one job script in a disposable KVM guest as this user'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "guest-job" -d 'Run a guest job spec (JSON): its checks, directories and working directory, then its program in place of this process'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "staged-prepare" -d 'eb-staged-rebuild\'s preparation program: with `--gid`, the staged trees and prepared module files of CONTEXT get the group and lose every permission of others before the swap'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "update-checkout" -d 'Move a checkout to its remote branch with `git fetch origin` and `git reset --keep @{upstream}`, then set the permissions MODES names on its top-level entries, without following a link'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "force-flags" -d 'Name the lines of LIST that force a reinstall (`-f`, `--force`) with the commit and author `git blame` records for each; with `--sendmail`, remind each author to remove the flag once the install is done'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "guest-home" -d 'Check the private home the host selected for a guest job and record the check in VERIFIED (status 120 when it does not hold)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "receipt" -d 'The admission receipt of a guest phase: `freeze RECEIPT CONTEXT`, `check|verify RECEIPT CMDLINE CONTEXT`, or `check-running RECEIPT CMDLINE CONTEXT LIST FOOTPRINT ARGV...` (status 2 on a refusal)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "cache-finalize" -d 'Run a site\'s cache finaliser as `[caches] finalize` describes it: modules through Lmod, then the pinned configuration\'s private copy'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "env-dump" -d 'Write the environment to FILE, NUL-separated'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "capture" -d 'Run the command with its standard output in FILE'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand exec; and __fish_seen_subcommand_from help" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run-batch" -l spec -d 'JSON batch specification written by `eb-pipeline run`' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run-batch" -l report -d 'Destination path for the atomic JSON batch report' -r -F
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand run-batch" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "check" -d 'Parse and validate a site file'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "schema" -d 'Print the site file reference: every key, type, default and meaning'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "init" -d 'Write a starter site file from a built-in template'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "explain" -d 'Print the resolved configuration of one or all targets'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "targets" -d 'Print the target names in file order, for a CI matrix or a shell loop'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "status" -d 'Print the last runs under the log root, newest first, from their summaries'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "metrics" -d 'Print Prometheus text, or a short JSON status, for one result file'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "plan" -d 'Compute phases, launch lines, environments and tool calls without executing'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "run" -d 'Execute the plan\'s phases as subprocesses'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "verify" -d 'Recompute the input record and check its inclusion proof'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "watch" -d 'Rebuild the recorded installs an EESSI change reaches, in dependency order'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "audit" -d 'Run eb-stack vulnerability checks and collect rebuild lists'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "closure" -d 'Publish or verify signed relocatable software closures via eb-local and eb-stack ledger'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "install" -d 'Install the release binaries the site file pins, or verify them'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "completions" -d 'Generate shell completion scripts from the clap command definition'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "man" -d 'Generate a section 1 man page from the clap command definition'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "anchor-hold" -d 'The admission anchor\'s batch program: waits until the job is cancelled. `run` writes it as the `#!` line of the anchor\'s script'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "exec" -d 'The steps a planned command runs on its node before the command itself; eb-pipeline writes these into the commands it plans'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "run-batch" -d 'Execute a grouped prelude batch spec inside a single scheduler allocation'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and not __fish_seen_subcommand_from check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help" -f -a "help" -d 'Print this message or the help of the given subcommand(s)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from closure" -f -a "publish" -d 'Export, optionally sign, and record a software closure in the stack ledger'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from closure" -f -a "verify" -d 'Verify a closure archive against configured OpenSSH signers and ledger public key'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "rebuild" -d 'A staged rebuild when this node has the line\'s module file, else plain eb'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "job-dir" -d 'Resolve and check the job\'s directory, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "commit-pins" -d 'Give a bare easybuild-easyconfigs repository the commits a list\'s `--from-commit` lines pin, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "shard-paths" -d 'Add the installed module trees and robot paths of this environment to a `stack shard` command, then run it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "licence-apply" -d 'Apply the site\'s licence permissions to what one line installed'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "cache" -d 'Run a target\'s `[caches] command` as `run` runs it after a clean build: in the target\'s cache allocation, with its module wrapper and environment. A site with caches off, or a target with no cache entry, exits 0'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "modules" -d 'Load the site\'s modules through Lmod, then run the command'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "log-dir" -d 'Create DIR and print its physical path as this node resolves it'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "clear-locks" -d 'Remove $EASYBUILD_INSTALLPATH_SOFTWARE/.locks, the EasyBuild installation locks an earlier run left'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "clean-trees" -d 'Empty $EASYBUILD_INSTALLPATH_MODULES and $EASYBUILD_INSTALLPATH_SOFTWARE before a regression build; dot-entries stay'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "kvm" -d 'Run one job script in a disposable KVM guest as this user'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "guest-job" -d 'Run a guest job spec (JSON): its checks, directories and working directory, then its program in place of this process'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "staged-prepare" -d 'eb-staged-rebuild\'s preparation program: with `--gid`, the staged trees and prepared module files of CONTEXT get the group and lose every permission of others before the swap'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "update-checkout" -d 'Move a checkout to its remote branch with `git fetch origin` and `git reset --keep @{upstream}`, then set the permissions MODES names on its top-level entries, without following a link'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "force-flags" -d 'Name the lines of LIST that force a reinstall (`-f`, `--force`) with the commit and author `git blame` records for each; with `--sendmail`, remind each author to remove the flag once the install is done'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "guest-home" -d 'Check the private home the host selected for a guest job and record the check in VERIFIED (status 120 when it does not hold)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "receipt" -d 'The admission receipt of a guest phase: `freeze RECEIPT CONTEXT`, `check|verify RECEIPT CMDLINE CONTEXT`, or `check-running RECEIPT CMDLINE CONTEXT LIST FOOTPRINT ARGV...` (status 2 on a refusal)'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "cache-finalize" -d 'Run a site\'s cache finaliser as `[caches] finalize` describes it: modules through Lmod, then the pinned configuration\'s private copy'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "env-dump" -d 'Write the environment to FILE, NUL-separated'
complete -c eb-pipeline -n "__fish_eb_pipeline_using_subcommand help; and __fish_seen_subcommand_from exec" -f -a "capture" -d 'Run the command with its standard output in FILE'

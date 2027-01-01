_eb__pipeline() {
    local i cur prev opts cmd
    COMPREPLY=()
    if [[ "${BASH_VERSINFO[0]}" -ge 4 ]]; then
        cur="$2"
    else
        cur="${COMP_WORDS[COMP_CWORD]}"
    fi
    prev="$3"
    cmd=""
    opts=""

    for i in "${COMP_WORDS[@]:0:COMP_CWORD}"; do
        case "${cmd},${i}" in
            ",$1") cmd="eb__pipeline" ;;
            eb__pipeline,audit) cmd="eb__pipeline__audit" ;;
            eb__pipeline,check) cmd="eb__pipeline__check" ;;
            eb__pipeline,closure) cmd="eb__pipeline__closure" ;;
            eb__pipeline,completions) cmd="eb__pipeline__completions" ;;
            eb__pipeline,explain) cmd="eb__pipeline__explain" ;;
            eb__pipeline,help) cmd="eb__pipeline__help" ;;
            eb__pipeline,init) cmd="eb__pipeline__init" ;;
            eb__pipeline,install) cmd="eb__pipeline__install" ;;
            eb__pipeline,man) cmd="eb__pipeline__man" ;;
            eb__pipeline,metrics) cmd="eb__pipeline__metrics" ;;
            eb__pipeline,plan) cmd="eb__pipeline__plan" ;;
            eb__pipeline,run) cmd="eb__pipeline__run" ;;
            eb__pipeline,schema) cmd="eb__pipeline__schema" ;;
            eb__pipeline,status) cmd="eb__pipeline__status" ;;
            eb__pipeline,targets) cmd="eb__pipeline__targets" ;;
            eb__pipeline,verify) cmd="eb__pipeline__verify" ;;
            eb__pipeline,watch) cmd="eb__pipeline__watch" ;;
        esac
    done

    case "${cmd}" in
        eb__pipeline)
            opts="-h -V --help --version check schema init explain targets status metrics plan run verify watch audit closure install completions man help"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__check)
            opts="-h --help --site --lists-dir --list --target --stack-checks --probe-tools --check-from-commit --easyconfigs-repo --easyblocks-repo --easybuild-version --gap-out --generation --shadow --licences --installed --built-sources --write-built-sources"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__install)
            opts="-h --help --site --verify --tool"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__init)
            opts="-h --help --template --out --list --hints"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__explain)
            opts="-h --help --site --target --build-type --format"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__targets)
            opts="-h --help --site --format"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__status)
            opts="-h --help --site --last --target --problems-only --lines --durations --compare --format"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__metrics)
            opts="-h --help --result --format"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__plan)
            opts="-h --help --site --target --list --package-plan --verify-package-plan --build-type --run-id --log-stamp --offline-bundle --require-offline --force --shard-plan --out"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__run)
            opts="-h --help --site --site-approvals --target --list --package-plan --verify-package-plan --build-type --run-id --log-stamp --offline-bundle --require-offline --force --shard-plan --pull --static --dry-run --result --env-diff --plan-out --locked --metrics-file --oom-preflight --node --summary --resume-result --verify-install --check-licences --check-built-sources"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__watch)
            opts="-h --help --site --target --build-type --run-id --log-stamp --dry-run --adopt --plan-out --result"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__audit)
            opts="-h --help --site --target --findings --cve --strict --out-dir"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__verify)
            opts="-h --help --site --list --recorded-list --target --from"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__closure)
            opts="-h --help publish verify"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__completions)
            opts="-h --help --shell --out-dir"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__pipeline__man)
            opts="-h --help --out-dir"
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
    esac
}
complete -F _eb__pipeline -o nosort -o bashdefault -o default eb-pipeline

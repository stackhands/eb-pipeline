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

    for i in "${COMP_WORDS[@]:0:COMP_CWORD}"
    do
        case "${cmd},${i}" in
            ",$1")
                cmd="eb__pipeline"
                ;;
            eb__pipeline,anchor-hold)
                cmd="eb__pipeline__subcmd__anchor__subcmd__hold"
                ;;
            eb__pipeline,audit)
                cmd="eb__pipeline__subcmd__audit"
                ;;
            eb__pipeline,check)
                cmd="eb__pipeline__subcmd__check"
                ;;
            eb__pipeline,closure)
                cmd="eb__pipeline__subcmd__closure"
                ;;
            eb__pipeline,completions)
                cmd="eb__pipeline__subcmd__completions"
                ;;
            eb__pipeline,exec)
                cmd="eb__pipeline__subcmd__exec"
                ;;
            eb__pipeline,explain)
                cmd="eb__pipeline__subcmd__explain"
                ;;
            eb__pipeline,help)
                cmd="eb__pipeline__subcmd__help"
                ;;
            eb__pipeline,init)
                cmd="eb__pipeline__subcmd__init"
                ;;
            eb__pipeline,install)
                cmd="eb__pipeline__subcmd__install"
                ;;
            eb__pipeline,man)
                cmd="eb__pipeline__subcmd__man"
                ;;
            eb__pipeline,metrics)
                cmd="eb__pipeline__subcmd__metrics"
                ;;
            eb__pipeline,plan)
                cmd="eb__pipeline__subcmd__plan"
                ;;
            eb__pipeline,run)
                cmd="eb__pipeline__subcmd__run"
                ;;
            eb__pipeline,run-batch)
                cmd="eb__pipeline__subcmd__run__subcmd__batch"
                ;;
            eb__pipeline,schema)
                cmd="eb__pipeline__subcmd__schema"
                ;;
            eb__pipeline,status)
                cmd="eb__pipeline__subcmd__status"
                ;;
            eb__pipeline,targets)
                cmd="eb__pipeline__subcmd__targets"
                ;;
            eb__pipeline,verify)
                cmd="eb__pipeline__subcmd__verify"
                ;;
            eb__pipeline,watch)
                cmd="eb__pipeline__subcmd__watch"
                ;;
            eb__pipeline__subcmd__closure,help)
                cmd="eb__pipeline__subcmd__closure__subcmd__help"
                ;;
            eb__pipeline__subcmd__closure,publish)
                cmd="eb__pipeline__subcmd__closure__subcmd__publish"
                ;;
            eb__pipeline__subcmd__closure,verify)
                cmd="eb__pipeline__subcmd__closure__subcmd__verify"
                ;;
            eb__pipeline__subcmd__closure__subcmd__help,help)
                cmd="eb__pipeline__subcmd__closure__subcmd__help__subcmd__help"
                ;;
            eb__pipeline__subcmd__closure__subcmd__help,publish)
                cmd="eb__pipeline__subcmd__closure__subcmd__help__subcmd__publish"
                ;;
            eb__pipeline__subcmd__closure__subcmd__help,verify)
                cmd="eb__pipeline__subcmd__closure__subcmd__help__subcmd__verify"
                ;;
            eb__pipeline__subcmd__exec,cache)
                cmd="eb__pipeline__subcmd__exec__subcmd__cache"
                ;;
            eb__pipeline__subcmd__exec,cache-finalize)
                cmd="eb__pipeline__subcmd__exec__subcmd__cache__subcmd__finalize"
                ;;
            eb__pipeline__subcmd__exec,capture)
                cmd="eb__pipeline__subcmd__exec__subcmd__capture"
                ;;
            eb__pipeline__subcmd__exec,clean-trees)
                cmd="eb__pipeline__subcmd__exec__subcmd__clean__subcmd__trees"
                ;;
            eb__pipeline__subcmd__exec,clear-locks)
                cmd="eb__pipeline__subcmd__exec__subcmd__clear__subcmd__locks"
                ;;
            eb__pipeline__subcmd__exec,commit-pins)
                cmd="eb__pipeline__subcmd__exec__subcmd__commit__subcmd__pins"
                ;;
            eb__pipeline__subcmd__exec,env-dump)
                cmd="eb__pipeline__subcmd__exec__subcmd__env__subcmd__dump"
                ;;
            eb__pipeline__subcmd__exec,force-flags)
                cmd="eb__pipeline__subcmd__exec__subcmd__force__subcmd__flags"
                ;;
            eb__pipeline__subcmd__exec,guest-home)
                cmd="eb__pipeline__subcmd__exec__subcmd__guest__subcmd__home"
                ;;
            eb__pipeline__subcmd__exec,guest-job)
                cmd="eb__pipeline__subcmd__exec__subcmd__guest__subcmd__job"
                ;;
            eb__pipeline__subcmd__exec,help)
                cmd="eb__pipeline__subcmd__exec__subcmd__help"
                ;;
            eb__pipeline__subcmd__exec,job-dir)
                cmd="eb__pipeline__subcmd__exec__subcmd__job__subcmd__dir"
                ;;
            eb__pipeline__subcmd__exec,kvm)
                cmd="eb__pipeline__subcmd__exec__subcmd__kvm"
                ;;
            eb__pipeline__subcmd__exec,licence-apply)
                cmd="eb__pipeline__subcmd__exec__subcmd__licence__subcmd__apply"
                ;;
            eb__pipeline__subcmd__exec,log-dir)
                cmd="eb__pipeline__subcmd__exec__subcmd__log__subcmd__dir"
                ;;
            eb__pipeline__subcmd__exec,modules)
                cmd="eb__pipeline__subcmd__exec__subcmd__modules"
                ;;
            eb__pipeline__subcmd__exec,rebuild)
                cmd="eb__pipeline__subcmd__exec__subcmd__rebuild"
                ;;
            eb__pipeline__subcmd__exec,receipt)
                cmd="eb__pipeline__subcmd__exec__subcmd__receipt"
                ;;
            eb__pipeline__subcmd__exec,shard-paths)
                cmd="eb__pipeline__subcmd__exec__subcmd__shard__subcmd__paths"
                ;;
            eb__pipeline__subcmd__exec,staged-prepare)
                cmd="eb__pipeline__subcmd__exec__subcmd__staged__subcmd__prepare"
                ;;
            eb__pipeline__subcmd__exec,update-checkout)
                cmd="eb__pipeline__subcmd__exec__subcmd__update__subcmd__checkout"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,cache)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__cache"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,cache-finalize)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__cache__subcmd__finalize"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,capture)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__capture"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,clean-trees)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__clean__subcmd__trees"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,clear-locks)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__clear__subcmd__locks"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,commit-pins)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__commit__subcmd__pins"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,env-dump)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__env__subcmd__dump"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,force-flags)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__force__subcmd__flags"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,guest-home)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__guest__subcmd__home"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,guest-job)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__guest__subcmd__job"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,help)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__help"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,job-dir)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__job__subcmd__dir"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,kvm)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__kvm"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,licence-apply)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__licence__subcmd__apply"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,log-dir)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__log__subcmd__dir"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,modules)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__modules"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,rebuild)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__rebuild"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,receipt)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__receipt"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,shard-paths)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__shard__subcmd__paths"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,staged-prepare)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__staged__subcmd__prepare"
                ;;
            eb__pipeline__subcmd__exec__subcmd__help,update-checkout)
                cmd="eb__pipeline__subcmd__exec__subcmd__help__subcmd__update__subcmd__checkout"
                ;;
            eb__pipeline__subcmd__help,anchor-hold)
                cmd="eb__pipeline__subcmd__help__subcmd__anchor__subcmd__hold"
                ;;
            eb__pipeline__subcmd__help,audit)
                cmd="eb__pipeline__subcmd__help__subcmd__audit"
                ;;
            eb__pipeline__subcmd__help,check)
                cmd="eb__pipeline__subcmd__help__subcmd__check"
                ;;
            eb__pipeline__subcmd__help,closure)
                cmd="eb__pipeline__subcmd__help__subcmd__closure"
                ;;
            eb__pipeline__subcmd__help,completions)
                cmd="eb__pipeline__subcmd__help__subcmd__completions"
                ;;
            eb__pipeline__subcmd__help,exec)
                cmd="eb__pipeline__subcmd__help__subcmd__exec"
                ;;
            eb__pipeline__subcmd__help,explain)
                cmd="eb__pipeline__subcmd__help__subcmd__explain"
                ;;
            eb__pipeline__subcmd__help,help)
                cmd="eb__pipeline__subcmd__help__subcmd__help"
                ;;
            eb__pipeline__subcmd__help,init)
                cmd="eb__pipeline__subcmd__help__subcmd__init"
                ;;
            eb__pipeline__subcmd__help,install)
                cmd="eb__pipeline__subcmd__help__subcmd__install"
                ;;
            eb__pipeline__subcmd__help,man)
                cmd="eb__pipeline__subcmd__help__subcmd__man"
                ;;
            eb__pipeline__subcmd__help,metrics)
                cmd="eb__pipeline__subcmd__help__subcmd__metrics"
                ;;
            eb__pipeline__subcmd__help,plan)
                cmd="eb__pipeline__subcmd__help__subcmd__plan"
                ;;
            eb__pipeline__subcmd__help,run)
                cmd="eb__pipeline__subcmd__help__subcmd__run"
                ;;
            eb__pipeline__subcmd__help,run-batch)
                cmd="eb__pipeline__subcmd__help__subcmd__run__subcmd__batch"
                ;;
            eb__pipeline__subcmd__help,schema)
                cmd="eb__pipeline__subcmd__help__subcmd__schema"
                ;;
            eb__pipeline__subcmd__help,status)
                cmd="eb__pipeline__subcmd__help__subcmd__status"
                ;;
            eb__pipeline__subcmd__help,targets)
                cmd="eb__pipeline__subcmd__help__subcmd__targets"
                ;;
            eb__pipeline__subcmd__help,verify)
                cmd="eb__pipeline__subcmd__help__subcmd__verify"
                ;;
            eb__pipeline__subcmd__help,watch)
                cmd="eb__pipeline__subcmd__help__subcmd__watch"
                ;;
            eb__pipeline__subcmd__help__subcmd__closure,publish)
                cmd="eb__pipeline__subcmd__help__subcmd__closure__subcmd__publish"
                ;;
            eb__pipeline__subcmd__help__subcmd__closure,verify)
                cmd="eb__pipeline__subcmd__help__subcmd__closure__subcmd__verify"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,cache)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__cache"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,cache-finalize)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__cache__subcmd__finalize"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,capture)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__capture"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,clean-trees)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__clean__subcmd__trees"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,clear-locks)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__clear__subcmd__locks"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,commit-pins)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__commit__subcmd__pins"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,env-dump)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__env__subcmd__dump"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,force-flags)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__force__subcmd__flags"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,guest-home)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__guest__subcmd__home"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,guest-job)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__guest__subcmd__job"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,job-dir)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__job__subcmd__dir"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,kvm)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__kvm"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,licence-apply)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__licence__subcmd__apply"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,log-dir)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__log__subcmd__dir"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,modules)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__modules"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,rebuild)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__rebuild"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,receipt)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__receipt"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,shard-paths)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__shard__subcmd__paths"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,staged-prepare)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__staged__subcmd__prepare"
                ;;
            eb__pipeline__subcmd__help__subcmd__exec,update-checkout)
                cmd="eb__pipeline__subcmd__help__subcmd__exec__subcmd__update__subcmd__checkout"
                ;;
            *)
                ;;
        esac
    done

    case "${cmd}" in
        eb__pipeline)
            opts="-h -V --help --version check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 1 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__anchor__subcmd__hold)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__audit)
            opts="-h --site --target --findings --cve --strict --out-dir --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --findings)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --cve)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --out-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__check)
            opts="-h --site --lists-dir --probe-tools --list --target --stack-checks --check-from-commit --easyconfigs-repo --easyblocks-repo --easybuild-version --gap-out --generation --shadow --licences --installed --built-sources --write-built-sources --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --lists-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --list)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --stack-checks)
                    COMPREPLY=($(compgen -W "files arch cuda-cc generation provided known-failures buildenv" -- "${cur}"))
                    return 0
                    ;;
                --easyconfigs-repo)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --easyblocks-repo)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --easybuild-version)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --gap-out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --generation)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --installed)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure)
            opts="-h --help publish verify help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__help)
            opts="publish verify help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__help__subcmd__help)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__help__subcmd__publish)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__help__subcmd__verify)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__publish)
            opts="-o -h --site --target --out --prefix --cpu-target --have --format --sign-key --grant --include-sources --include-logs --json --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                -o)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --prefix)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --cpu-target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --have)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --format)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --sign-key)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --grant)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__closure__subcmd__verify)
            opts="-h --site --sig --allowed-signers --ledger-proof --ledger-pubkey --json --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --sig)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --allowed-signers)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --ledger-proof)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --ledger-pubkey)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__completions)
            opts="-h --shell --out-dir --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --shell)
                    COMPREPLY=($(compgen -W "bash zsh fish" -- "${cur}"))
                    return 0
                    ;;
                --out-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec)
            opts="-h --help rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__cache)
            opts="-h --site --target --build-type --run-id --log --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --run-id)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --log)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__cache__subcmd__finalize)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__capture)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__clean__subcmd__trees)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__clear__subcmd__locks)
            opts="-h --site-prefix --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site-prefix)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__commit__subcmd__pins)
            opts="-h --git --repo --url --fallback-url --branch --list --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --git)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --repo)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --url)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --fallback-url)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --branch)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --list)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__env__subcmd__dump)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__force__subcmd__flags)
            opts="-h --git --sendmail --repo --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --git)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --sendmail)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --repo)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__guest__subcmd__home)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__guest__subcmd__job)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help)
            opts="rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__cache)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__cache__subcmd__finalize)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__capture)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__clean__subcmd__trees)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__clear__subcmd__locks)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__commit__subcmd__pins)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__env__subcmd__dump)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__force__subcmd__flags)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__guest__subcmd__home)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__guest__subcmd__job)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__help)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__job__subcmd__dir)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__kvm)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__licence__subcmd__apply)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__log__subcmd__dir)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__modules)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__rebuild)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__receipt)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__shard__subcmd__paths)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__staged__subcmd__prepare)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__help__subcmd__update__subcmd__checkout)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__job__subcmd__dir)
            opts="-h --resume --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__kvm)
            opts="-h --runtime-root --receipt-digest --root --ro --rw --cpus --mem --cpu --home --cwd --logdir --timeout --site-arch --identity --kvm-device --shell --guest-init --guest-link --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --runtime-root)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --receipt-digest)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --root)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --ro)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --rw)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --cpus)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --mem)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --cpu)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --home)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --cwd)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --logdir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --timeout)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --site-arch)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --identity)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --kvm-device)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --guest-init)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --guest-link)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__licence__subcmd__apply)
            opts="-h --easyconfig --recipe --status --line-option --log-dir --stem --licensed --group --below --robot-paths-from-eb --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --easyconfig)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --recipe)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --status)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --line-option)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --log-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --stem)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --licensed)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --group)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --below)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__log__subcmd__dir)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__modules)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__rebuild)
            opts="-h --module --mode-file --roots-from-env --staged --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --module)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --mode-file)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --staged)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__receipt)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__shard__subcmd__paths)
            opts="-h --modulepath-match --module-dir --robot-paths --build-robot-paths --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --modulepath-match)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --module-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__staged__subcmd__prepare)
            opts="-h --gid --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --gid)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__exec__subcmd__update__subcmd__checkout)
            opts="-h --git --repo --branch --modes --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --git)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --repo)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --branch)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --modes)
                    COMPREPLY=($(compgen -W "easyconfigs easyblocks" -- "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__explain)
            opts="-h --site --target --build-type --format --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --format)
                    COMPREPLY=($(compgen -W "toml json" -- "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help)
            opts="check schema init explain targets status metrics plan run verify watch audit closure install completions man anchor-hold exec run-batch help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__anchor__subcmd__hold)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__audit)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__check)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__closure)
            opts="publish verify"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__closure__subcmd__publish)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__closure__subcmd__verify)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__completions)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec)
            opts="rebuild job-dir commit-pins shard-paths licence-apply cache modules log-dir clear-locks clean-trees kvm guest-job staged-prepare update-checkout force-flags guest-home receipt cache-finalize env-dump capture"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__cache)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__cache__subcmd__finalize)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__capture)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__clean__subcmd__trees)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__clear__subcmd__locks)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__commit__subcmd__pins)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__env__subcmd__dump)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__force__subcmd__flags)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__guest__subcmd__home)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__guest__subcmd__job)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__job__subcmd__dir)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__kvm)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__licence__subcmd__apply)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__log__subcmd__dir)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__modules)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__rebuild)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__receipt)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__shard__subcmd__paths)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__staged__subcmd__prepare)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__exec__subcmd__update__subcmd__checkout)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 4 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__explain)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__help)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__init)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__install)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__man)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__metrics)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__plan)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__run)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__run__subcmd__batch)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__schema)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__status)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__targets)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__verify)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__help__subcmd__watch)
            opts=""
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 3 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__init)
            opts="-h --template --list --out --hints --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --template)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__install)
            opts="-h --site --verify --tool --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --tool)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__man)
            opts="-h --out-dir --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --out-dir)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__metrics)
            opts="-h --result --format --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --result)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --format)
                    COMPREPLY=($(compgen -W "prometheus json" -- "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__plan)
            opts="-h --site --list --package-plan --verify-package-plan --target --build-type --run-id --log-stamp --offline-bundle --require-offline --force --out --shard-plan --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --list)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --package-plan)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --run-id)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --log-stamp)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --offline-bundle)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --force)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --shard-plan)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__run)
            opts="-h --site --list --package-plan --verify-package-plan --target --build-type --run-id --log-stamp --offline-bundle --require-offline --force --result --plan-out --metrics-file --shard-plan --dry-run --oom-preflight --node --summary --resume-result --verify-install --check-licences --check-built-sources --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --list)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --package-plan)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --run-id)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --log-stamp)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --offline-bundle)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --force)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --result)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --plan-out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --metrics-file)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --shard-plan)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --node)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --summary)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --resume-result)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__run__subcmd__batch)
            opts="-h --spec --report --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --spec)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --report)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__schema)
            opts="-h --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__status)
            opts="-h --site --target --last --problems-only --format --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --last)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --format)
                    COMPREPLY=($(compgen -W "text json" -- "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__targets)
            opts="-h --site --format --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --format)
                    COMPREPLY=($(compgen -W "text json" -- "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__verify)
            opts="-h --site --list --recorded-list --target --build-type --from --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --list)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --from)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
        eb__subcmd__pipeline__subcmd__watch)
            opts="-h --site --target --build-type --run-id --log-stamp --dry-run --adopt --plan-out --result --help"
            if [[ ${cur} == -* || ${COMP_CWORD} -eq 2 ]] ; then
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
                --site)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --target)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --build-type)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --run-id)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --log-stamp)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --plan-out)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                --result)
                    COMPREPLY=($(compgen -f "${cur}"))
                    return 0
                    ;;
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
    esac
}

if [[ "${BASH_VERSINFO[0]}" -eq 4 && "${BASH_VERSINFO[1]}" -ge 4 || "${BASH_VERSINFO[0]}" -gt 4 ]]; then
    complete -F _eb__pipeline -o nosort -o bashdefault -o default eb-pipeline
else
    complete -F _eb__pipeline -o bashdefault -o default eb-pipeline
fi

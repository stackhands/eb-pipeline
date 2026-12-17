function __fish_eb_pipeline_needs_command
    set -l cmd (commandline -opc)
    if test (count $cmd) -eq 1
        return 0
    end
    return 1
end

complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s h -l help -d 'Print help'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -s V -l version -d 'Print version'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "check" -d 'Parse and validate a site file'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "schema" -d 'Print the site file reference'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "init" -d 'Write a starter site file from a built-in template'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "explain" -d 'Print the resolved configuration of one or all targets'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "targets" -d 'Print the target names in file order'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "status" -d 'Print the last runs under the log root'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "metrics" -d 'Print Prometheus text or JSON status for one result file'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "plan" -d 'Compute phases, launch lines, environments and tool calls'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "run" -d 'Execute the plan phases as subprocesses'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "verify" -d 'Recompute the input record and check its inclusion proof'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "watch" -d 'Rebuild recorded installs an EESSI change reaches'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "audit" -d 'Run eb-stack vulnerability checks and collect rebuild lists'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "closure" -d 'Publish or verify signed relocatable software closures'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "install" -d 'Install the release binaries the site file pins, or verify them'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "completions" -d 'Generate shell completion scripts'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "man" -d 'Generate a section 1 man page'
complete -c eb-pipeline -n "__fish_eb_pipeline_needs_command" -f -a "help" -d 'Print help'

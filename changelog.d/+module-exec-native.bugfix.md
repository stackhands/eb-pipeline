`__module-exec` finds and applies the module setup in Zig and starts no shell.
A setup file with no module command leaves `LMOD_CMD` and `MODULES_CMD` from the environment unread.
EESSI's Lmod and `MODULEPATH` come from one repository, `EESSI_CVMFS_REPO` when it is set, and otherwise `/cvmfs/software.eessi.io`.
A modulecmd path in a `#` comment names no command, and a later executable modulecmd path is tried when an earlier one is missing.
The `LMOD_CMD` or `MODULES_CMD` a setup file assigns stays when a sourced file returns no command.

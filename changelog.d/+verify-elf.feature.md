`eb-pipeline plan --verify-elf` adds an `elf-check:MODULE` command for each package-plan module.
`eb-pipeline run --verify-elf` runs that command after a clean build.
The command reads the ELF files in the module's install directory after that module loads.
It accepts an interpreter, `DT_RPATH` or `DT_RUNPATH` only under the EESSI repository, the site's install prefix, or the module installation directory.
A `$ORIGIN` path that resolves inside one of those roots is accepted, including `$ORIGIN/../lib`.
The plan names the installation directory from the recipe `name` and its full version.
When the loaded module's `EBROOT` directory is absolute and has no `..` component, that directory is checked.
`EBROOT` uses EasyBuild's name: `+` becomes `PLUS`, `-` becomes `MIN`, `.` is dropped, and the name is then upper case.
`SciPy-bundle/2023.06` sets `EBROOTSCIPYMINBUNDLE`.
The software root is the line's last `--installpath-software`, else `software` under its last `--installpath`.
With `modules.eessi.site_install` and no install path on the line, the plan names `<EASYBUILD_INSTALLPATH>/software` and the check replaces that prefix from the loaded modules.
The check maps each installed file and releases that mapping after the inspection.
A plain file of any size stays ignored.
A second `PT_INTERP` or a second `PT_DYNAMIC` makes the file malformed.
An empty `PT_INTERP` makes the file malformed.
A dynamic section without `DT_NULL` makes the file malformed.
Every `DT_RPATH` and `DT_RUNPATH` entry is read in file order.

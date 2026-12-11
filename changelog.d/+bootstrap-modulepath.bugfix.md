The module wrapper puts `modules.eessi.bootstrap_modulepath` on `MODULEPATH` after `module purge`, so an `init` module that lives there, such as a site EasyBuild, loads.

Harden closure verification/publishing, OOM preflight, CVE auditing, archive checks, and release gates:

- Fail closed in `closure verify` (`exit 75`) when `allowed_signers` or `ledger_pubkey` is configured and the detached `.sig` or `.ledger-proof.json` is absent.
- Forward target `cpu_target` in `closure publish`, verify detached `.sig` presence after signing, attach a deterministic `build.event_id` for idempotent ledger appends, and allocate temporary ledger records with `O_CREAT | O_EXCL` (`0600`).
- Support `--node auto` (Slurm / `/proc/meminfo` detection) and forward configured `--easyconfigs` in `--oom-preflight`, and honor `EB_STACK_BIN` in `eb-retry-list`.
- Pass `site.stack_generation` (rather than `EESSI_VERSION`) to `eb-stack component-reach --generation` in `audit --cve`, and refuse symlinked `work` directories.
- Decode multi-member gzip streams (`MultiGzDecoder`) and permit safe archive-internal relative symlinks in `eb-cvmfs` archive inspection, and parse Lua long-bracket strings (`[[...]]`, `[=[...]=]`) in `eessi::scan`.
- Declare all 7 workspace binaries explicitly in `Cargo.toml` and run `cargo test --locked` in `release.yml` before packaging release artifacts.

# Security Policy

## Supported versions

Security fixes apply to the latest tagged release (`vX.Y.Z`) on `main`.

## Trust boundaries

- A site TOML file names prefixes, accounts, scheduler launch lines, and what
  a run is allowed to touch. Review an untrusted site file before
  `eb-pipeline` acts on it, and keep it out of a world-writable directory.
- Scheduler launch lines are started as given. Use absolute programs and
  arguments, under the account that owns the build, with least-privilege
  credentials and without unrelated secrets in the environment.
- An `ssh://` checkout and a KVM guest are isolation boundaries. A guest runs
  one job with the shares, links, and identity the launch names, and must not
  inherit unrelated host credentials.
- RFC 9162 input attestation records a hash of the exact inputs. Treat the
  sidecar log, its key, and the trusted verifier lines as part of the
  security surface.
- Treat release archives, their checksums, and `build.zig.zon` dependency
  hashes as part of the security surface. Check a release archive against its
  published checksum before installing it.

## Reporting a vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Email the maintainer privately at [rgoswami@ieee.org](mailto:rgoswami@ieee.org)
with the affected version/tag or commit SHA, a minimal reproducer, and the
observed impact. Do not include credentials or private site configuration.

## Response targets

- **Acknowledgment:** within 2 business days
- **Initial triage and severity assessment:** within 5 business days
- **Critical / High vulnerabilities:** patched, tagged (`security(...)`), and
  documented in `CHANGELOG.md` as a top priority

## Safe harbor

Good-faith security research that avoids degrading service availability or
exfiltrating user data will not face legal action.

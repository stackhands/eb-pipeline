# Releasing

The [release guide](https://github.com/stackhands/.github/blob/main/RELEASING.md) has the steps.
`main` takes changes from pull requests only, so a release gets a branch `chore/release-X.Y.Z`.
The release stays a draft until a person publishes it.

## Before the version moves

The paragraph of `docs/orgmode/howto/install.org` that says what the previous release lacks describes the new one after the release.

## What the release has

- Three archives: `x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl` are static, and `x86_64-unknown-linux-gnu` links glibc 2.34.
  A static binary reads only `/etc/passwd` and `/etc/group`, and the third archive serves a site with a directory service.
  It holds the static `eb-pipeline` as `eb-pipeline-guest-init`.
- The checksum of each archive in a file of its own.
- `eb-pipeline-cli-assets.tar.gz` with the completions and the man page, and `source.tar.gz`.

Each archive has every program that `.github/release-binaries.txt` lists, and that list matches `build.zig`.
The workflow stops otherwise.

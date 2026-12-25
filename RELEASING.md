# Releasing

A release is a signed tag `vX.Y.Z` on `main`. The `release` workflow runs
on the tag and:

1. refuses the tag unless its commit is an ancestor of `main`, it equals
   `v` plus the `.version` in `build.zig.zon`, and `CHANGELOG.md` has a
   section for that version;
2. runs the Zig unit tests and Python black-box CLI integration test suite,
   then builds static `x86_64-unknown-linux-musl` and
   `aarch64-unknown-linux-musl` `tar.xz` archives plus an
   `x86_64-unknown-linux-gnu` archive (pinned to `GLIBC_2.34` for NSS and
   bundling the static musl `eb-pipeline` as `eb-pipeline-guest-init`) with
   Zig 0.17.1; each archive must contain every binary named in
   `.github/release-binaries.txt`, and that list must match the executables
   installed by `build.zig`;
3. checks each per-archive `.sha256` and writes `sha256.sum` over all three
   binary archives, `eb-pipeline-cli-assets.tar.gz` and `source.tar.gz`;
4. attaches a build provenance attestation to every archive;
5. opens a draft release with the archives, the checksums and the
   changelog section as notes.

Publishing the draft stays manual.

`cog bump` does the mechanical part. `cog.toml` runs `tools/release-prepare`
before the bump commit; the script's header lists what it sets and what it
leaves to a person.

## Steps

1. Branch from `main`: `git switch -c chore/release-X.Y.Z origin/main`.
2. Edit, in a commit of its own, the paragraph of
   `docs/orgmode/howto/install.org` that says what the previous release
   lacks.
3. `cog bump --minor` (or `--patch`, `--major`, `--version X.Y.Z`). It runs
   the hook, commits `chore(version): X.Y.Z` and creates the tag on that
   commit. `cog bump --minor --dry-run` prints the version only.
4. Push the branch, open the pull request, and merge it with a merge commit
   once its checks pass, so the tagged commit is on `main`.
5. Sign the tag and push it:
   `git tag -s -f vX.Y.Z -m "eb-pipeline X.Y.Z" 'vX.Y.Z^{}' && git push origin vX.Y.Z`.
6. Approve the `release` environment deployment the workflow run waits
   on, after checking the run is for the tag just pushed.
7. Check the draft release: three archives (`x86_64-unknown-linux-musl`,
   `aarch64-unknown-linux-musl`, `x86_64-unknown-linux-gnu`), their
   `.sha256` files, `eb-pipeline-cli-assets.tar.gz`, `source.tar.gz`,
   `sha256.sum`, the notes, and the attestations
   (`gh attestation verify FILE --repo stackhands/eb-pipeline`).
8. Publish the draft. Assets cannot change after that, so nothing is added
   to a published release.

A failed guard leaves no release. Fix the version or changelog, delete the
tag locally and on the remote, and tag again.

## What protects a release

The ancestry check at the start of the `release` workflow stops a tag pushed
on the wrong commit by mistake. It does not stop a person with write access
who tags a commit carrying its own edited `release.yml`: the workflow that
runs is the one in the tagged commit, and that copy can drop the check.
Repository settings cover that case:

- a tag ruleset on `v*` that restricts who creates, moves or deletes release
  tags.
- the `release` environment, which the job holding `contents: write`,
  `id-token: write` and `attestations: write` runs in. The environment has a
  required reviewer and a deployment rule that admits `v*` tags only, so no
  workflow copy reaches those permissions without a second person approving
  the run.

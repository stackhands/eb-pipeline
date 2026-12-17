#!/bin/bash
# The installs that docs/orgmode/howto/install.org shows: a release from
# GitHub, checked against its checksum, and a build from a clone of this
# checkout with Zig 0.17.1, then the failures its table lists.
#
# It needs the network and Zig 0.17.1, so the docs job of the CI workflow
# does not run it.
# shellcheck disable=SC2016 # commands stay quoted as the pages show them

# lib.sh moves HOME and PATH; keep the Zig toolchain of the user who runs this.
zig_bin=$(command -v zig)
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname -- "$0")/lib.sh"

export WORK=$HOME/install
mkdir -p "$WORK" "$HOME/.local/bin"
cd "$WORK"
# The pages run the eb-pipeline they install, not the one lib.sh links.
rm "$HOME/.local/bin/eb-pipeline"
PATH=$HOME/.local/bin:$PATH:$(dirname -- "$zig_bin")
export PATH

release=https://github.com/stackhands/eb-pipeline/releases/download/v0.7.0
archive=eb-pipeline-x86_64-unknown-linux-musl.tar.xz

run "curl -fsSLO $release/$archive
curl -fsSLO $release/$archive.sha256
sha256sum -c $archive.sha256"
expect_status 0
expect_line "$archive: OK"

run "tar -xJf $archive
ls ${archive%.tar.xz}"
expect_status 0
expect_line 'eb-pipeline'

run "install -D -m 755 ${archive%.tar.xz}/eb-pipeline ~/.local/bin/eb-pipeline
command -v eb-pipeline
eb-pipeline --help >/dev/null
eb-pipeline --version"
expect_status 0
expect_line 'eb-pipeline 0.7.0'

git clone --quiet "$root" eb-pipeline
cd eb-pipeline

run 'zig build -Drelease=true --prefix ~/.local
for cmd in eb-pipeline eb-retry-list eb-shard-weights eb-test-map eb-junit eb-cvmfs eb-admin-report; do
    command -v "$cmd"
    "$cmd" --help >/dev/null
done
eb-pipeline --version'
expect_status 0
expect_line "eb-pipeline $(crate_version)"

run 'eb-pipeline targets --help | head -n 1'
expect_status 0
expect_line 'Print the target names in file order, for a CI matrix or a shell loop'

# An archive that is not the one the checksum names.
cd "$WORK"
printf x >>"$archive"
run "sha256sum -c $archive.sha256"
expect_status 1
expect_line "$archive: FAILED"

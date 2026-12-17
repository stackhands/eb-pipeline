#!/bin/bash
# The commands of the tutorial, docs/orgmode/tutorials/first-build-list.org,
# in order; lib.sh puts the eb-pipeline of this checkout where
# `zig build --prefix ~/.local` puts it. Checks the exit statuses and the
# lines the page explains.
# shellcheck disable=SC2016 # commands stay quoted as the page shows them

# Build the tutorial binary from this checkout when it is missing.
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
bin=${DOCS_EB_PIPELINE:-$root/zig-out/bin/eb-pipeline}
if [ ! -x "$bin" ]; then
    (cd "$root" && zig build)
fi

# lib.sh moves HOME and PATH; keep zig on PATH for `zig version` if present.
zig_bin=$(command -v zig || true)
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname -- "$0")/lib.sh"
snippets=$pages/tutorials/first-build-list
if [ -n "$zig_bin" ]; then
    PATH=$PATH:$(dirname -- "$zig_bin")
    run 'zig version'
    expect_status 0
fi

run 'eb-pipeline --version'
expect_status 0
expect_line "eb-pipeline $(crate_version)"

run 'export WORK=$HOME/eb-tutorial
mkdir -p "$WORK"
cd "$WORK"'
expect_status 0

run "$(cat "$snippets/eb.sh")"
expect_status 0

run 'export PATH="$WORK/bin:$PATH"
command -v eb'
expect_line '$WORK/bin/eb'

run "$(cat "$snippets/site.sh")"
expect_status 0

run 'eb-pipeline check --site site.toml'
expect_status 0
expect_line 'INFO [check] example: site file is valid'

run "cat > build.list <<'EOF'
Example-1.0-GCCcore-15.2.0.eb
zlib-1.3.1-GCCcore-15.2.0.eb --rebuild
EOF"
expect_status 0

run 'eb-pipeline run --site site.toml --list build.list --target cpu --build-type production --dry-run'
expect_status 0
expect_line '[build] eb Example-1.0-GCCcore-15.2.0.eb'
expect_line '[build] eb zlib-1.3.1-GCCcore-15.2.0.eb --rebuild'
expect_line 'INFO [run] cpu: dry run: nothing executed'
# The page shows the dry run, the run log and the result. A reader
# compares those blocks with what this script just printed, including
# the checks phase a site file without [checks] leaves out.
page=$pages/tutorials/first-build-list.org
grep -Fx 'git checkout main' "$page" >/dev/null || {
    echo "the tutorial must follow main rather than pin a moving main commit" >&2
    exit 1
}
grep -F '# [checks] not configured' "$page" >/dev/null || {
    echo "the tutorial dry-run example has no '# [checks] not configured' line" >&2
    exit 1
}
grep -F 'INFO [checks] cpu: not configured' "$page" >/dev/null || {
    echo "the tutorial run example has no checks event" >&2
    exit 1
}
grep -F '"checks",' "$page" >/dev/null || {
    echo "the tutorial result example leaves checks out of not_configured" >&2
    exit 1
}

run 'eb-pipeline run --site site.toml --list build.list --target cpu --build-type production --result result.json
echo $?'
expect_line 'INFO [build] cpu: Example-1.0-GCCcore-15.2.0: ok'
expect_line 'INFO [build] cpu: zlib-1.3.1-GCCcore-15.2.0: ok'
expect_line 0

run 'cat result.json'
expect_line '  "exit_code": 0,'
expect_line '    "success": 2'

run 'cat logs/*/cpu/Example-1.0-GCCcore-15.2.0.stdout.log'
expect_status 0
expect_line 'eb Example-1.0-GCCcore-15.2.0.eb'
expect_line 'EASYBUILD_BUILDPATH=$WORK/scratch/build'

# The log directory is named after the second the run starts in, and the next
# run needs a directory of its own.
sleep 1

run "cat > build.list <<'EOF'
Example-1.0-GCCcore-15.2.0.eb
Broken-1.0-GCCcore-15.2.0.eb
zlib-1.3.1-GCCcore-15.2.0.eb --rebuild
EOF"
expect_status 0

run 'eb-pipeline run --site site.toml --list build.list --target cpu --build-type production --result result.json
echo $?'
expect_line 'ERROR [build] cpu: Broken-1.0-GCCcore-15.2.0: failed (exit 1)'
expect_line 'INFO [build] cpu: zlib-1.3.1-GCCcore-15.2.0: ok'
expect_line 1

run "grep -A3 '\"counts\"' result.json"
expect_line '    "failed": 1,'
expect_line '    "success": 2'

run 'cat logs/*/cpu/Broken-1.0-GCCcore-15.2.0.stdout.log'
expect_status 0
expect_line 'ERROR: cannot build Broken-1.0-GCCcore-15.2.0.eb'

run 'cd
rm -rf "$WORK"'
expect_status 0

#!/usr/bin/env bash
# The same random sessions on the booth's LiveView of another revision and on this working tree.
#   test/rigs/booth_diff.sh [old-ref=origin/main] [first-seed=1] [sessions=60]
# One session alone also keeps every page: KEEP=/some/dir test/rigs/booth_diff.sh origin/main 4001 1
# Needs this tree's test build; the other revision starts from a copy of it. MIX_ENV is test.
set -euo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
ref=${1:-origin/main} first=${2:-1} count=${3:-60}
work=$(mktemp -d)
keep=${KEEP:-$work}
test=test/beatgrid_web/live/zz_booth_trace_test.exs
clean() { rm -f "$here/$test"; git -C "$here" worktree remove --force "$work/tree"; rm -r "$work"; }
git -C "$here" worktree add -q --detach "$work/tree" "$ref"
trap clean EXIT
cp -R "$here/deps" "$here/_build" "$work/tree/"
play() {
  mkdir -p "$2"
  cp "$here/test/rigs/booth_trace.exs" "$1/$test"
  (cd "$1" && MIX_ENV=test TRACE_OUT=$2 TRACE_FIRST=$first TRACE_COUNT=$count TRACE_PAGES=$([ "$count" = 1 ] && echo 1 || true) mix test "$test" | tail -3)
}
play "$work/tree" "$keep/old"
play "$here" "$keep/new"
node "$here/test/rigs/compare.mjs" "$keep/old" "$keep/new"

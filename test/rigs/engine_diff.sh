#!/usr/bin/env bash
# The same random nights on the engine of another revision and on this working tree.
#   test/rigs/engine_diff.sh [old-ref=origin/main] [first-seed=1] [nights=200]
set -euo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
ref=${1:-origin/main} first=${2:-1} count=${3:-200}
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
mkdir "$work/tree" "$work/old" "$work/new"
git -C "$here" archive "$ref" assets/js test/js | tar -x -C "$work/tree"
# Four parts at once: each tree in two halves.
half=$(((count + 1) / 2))
for from in "$first" $((first + half)); do
  for side in old new; do
    root=$here
    if [ $side = old ]; then root=$work/tree; fi
    ROOT=$root OUT=$work/$side FIRST=$from COUNT=$half node --test "$here/test/rigs/engine_trace.mjs" > "$work/$side.$from.log" 2>&1 &
  done
done
# A night that breaks leaves its trace: the comparison says what happened.
wait
grep -h '^# night' "$work"/*.log | head -4 || true
node "$here/test/rigs/compare.mjs" "$work/old" "$work/new"

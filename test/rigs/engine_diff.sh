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
  batch=$half
  if [ "$from" -ne "$first" ]; then batch=$((count - half)); fi
  if [ "$batch" -eq 0 ]; then continue; fi
  for side in old new; do
    root=$here
    if [ $side = old ]; then root=$work/tree; fi
    ROOT=$root OUT=$work/$side FIRST=$from COUNT=$batch node --test "$here/test/rigs/engine_trace.mjs" > "$work/$side.$from.log" 2>&1 &
  done
done
# A night that breaks leaves its trace: the comparison says what happened.
wait
grep -h '^# night' "$work"/*.log | head -4 || true
# Equal crashes and missing traces on both sides are not evidence of equivalence.
for side in old new; do
  for ((seed=first; seed<first+count; seed++)); do
    if [ ! -s "$work/$side/$seed.txt" ]; then echo "Missing $side trace for seed $seed" >&2; exit 1; fi
  done
  if grep -H '^CRASH ' "$work/$side"/*.txt; then exit 1; fi
done
node "$here/test/rigs/compare.mjs" "$work/old" "$work/new"
awk '/^decoded / { drops += $2; ticks += $3; nights++ }
     END { printf "%d decoded nights, %d drops, %d entry ticks compared\n", nights, drops, ticks }' "$work"/new/*.txt

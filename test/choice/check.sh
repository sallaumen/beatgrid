#!/bin/bash
set -euo pipefail
[[ "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted ]]
dir=$(mktemp -d "$RUNNER_TEMP/ensaio escolha.XXXXXXXX")
dump="$dir/PRIVATE cópia.dump"
env -i HOME="$HOME" PATH="$PATH" LANG=en_US.UTF-8 MIX_ENV=test mix run --no-start test/choice/rehearse.exs "$dir"
PGPASSWORD=postgres /usr/lib/postgresql/16/bin/pg_dump -h 127.0.0.1 -p 5434 -U postgres -w -Fc -f "$dump" beatgrid_test
before=$(sha256sum "$dump")
chmod 400 "$dump"
# Run once directly so an implementation error on these synthetic rows is diagnosable.
env -i HOME="$HOME" PATH="$PATH" LANG=en_US.UTF-8 elixir priv/scripts/choice.exs "$dump"
bin/medir-sugestoes "$dump" > "$dir/full" 2>&1
bin/medir-sugestoes "$dump" "$(cat "$dir/pick")" > "$dir/selected" 2>&1
[[ "$before" == "$(sha256sum "$dump")" ]]
for sample in full selected; do
  ! grep -Eq 'PRIVATE|digest-|/set/|[a-f0-9]{8}-' "$dir/$sample" || exit 1
done
grep -Fx "2 6 $(cat "$dir/all")" "$dir/full"
grep -Fx "1 5 $(cat "$dir/one")" "$dir/selected"
head -c 256 "$dump" > "$dir/PRIVATE broken"
for file in "$dir/PRIVATE broken" "$dir/PRIVATE missing"; do
  if bin/medir-sugestoes "$file" > "$dir/error" 2>&1; then exit 1; fi
  ! grep PRIVATE "$dir/error" || exit 1
done
if bin/medir-sugestoes "$dump" /set/missing > "$dir/error" 2>&1; then exit 1; fi
echo 'Private replay matches both real panel baselines'

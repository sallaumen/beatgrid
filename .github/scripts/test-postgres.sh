#!/usr/bin/env bash
# Private cluster per hosted runner. Leave the runner's system cluster alone.
set -euo pipefail

bin=/usr/lib/postgresql/16/bin
if [[ ! -x "$bin/initdb" ]]; then
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends postgresql-16
fi

dir=$(mktemp -d "${RUNNER_TEMP:?}/beatgrid-db.XXXXXXXX")
"$bin/initdb" -D "$dir/data" -U postgres --encoding=UTF8 --auth-local=trust \
  --auth-host=scram-sha-256 --pwfile=<(printf '%s\n' postgres)
"$bin/pg_ctl" -D "$dir/data" -l "$dir/server.log" \
  -o "-h 127.0.0.1 -p 5434 -k $dir" -w start || { cat "$dir/server.log"; exit 1; }

version=$(PGPASSWORD=postgres "$bin/psql" -XAt -h 127.0.0.1 -p 5434 -U postgres -d postgres -c 'SHOW server_version_num')
[[ "$version" == 16???? ]]

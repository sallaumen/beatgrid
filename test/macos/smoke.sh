#!/bin/bash
# Only runs with a disposable HOME and a packaged release. No user data or provider calls.
set -euo pipefail
: "${1:?path to a packaged release}"
pkg=$(cd "$1" && pwd -P)
bash "$(dirname "$0")/guardrails.sh" "$pkg/desktop"
export HOME
HOME=$(mktemp -d)
export BEATGRID_MAC_PORT=24317 BEATGRID_MAC_DB_PORT=25437
root="$HOME/.beatgrid-mac"
mkdir -p "$root"
trap 'tail -n 30 "$root/server.log" "$root/database.log" || true' ERR
"$pkg/desktop" prepare
"$pkg/desktop" install
curl -fsS http://127.0.0.1:24317/ > "$HOME/home.html"
grep -q 'data-phx-main' "$HOME/home.html"
test -d "$HOME/Music/Beatgrid/_Inbox"
test -s "$root/.env"
printf 'keep' > "$HOME/Music/Beatgrid/_Inbox/probe"
echo '# saved' >> "$root/.env"
# Persist a real curation edit across the upgrade. Seeding again would overwrite it.
tools=("$root"/tools-*/bin)
query() {
  PGPASSWORD="$(cat "$root/database.key")" "${tools[0]}/psql" -XAt -v ON_ERROR_STOP=1 \
    -U beatgrid -h 127.0.0.1 -p "$BEATGRID_MAC_DB_PORT" -d postgres -c "$1"
}
query "UPDATE genre_folders SET description = 'keep me' WHERE key = 'mpb'"
"$pkg/desktop" stop
"$pkg/desktop" start
"$pkg/desktop" stop
"$pkg/desktop" install
test -s "$root/previous.dump"
test "$(query "SELECT description FROM genre_folders WHERE key = 'mpb'")" = 'keep me'
"$pkg/desktop" stop
mv "$root/previous.dump" "$root/first-upgrade.dump"

# The launcher records the installed version after the first successful
# install. Simulate losing only the separate, zero-byte seed marker.
echo mac-1 > "$root/installed"
rm "$root/seeded"
"$pkg/desktop" install
grep -q saved "$root/.env"
grep -q keep "$HOME/Music/Beatgrid/_Inbox/probe"
test -s "$root/previous.dump"
test "$(query "SELECT description FROM genre_folders WHERE key = 'mpb'")" = 'keep me'
"${tools[0]}/pg_restore" --list "$root/previous.dump" > "$HOME/backup.txt"
grep -q 'TABLE DATA public genre_folders' "$HOME/backup.txt"

# A server that died comes back on the next start.
kill -KILL "$(cat "$root/server.pid")"
"$pkg/desktop" start
curl -fsS "http://127.0.0.1:$BEATGRID_MAC_PORT/" | grep -q 'data-phx-main'

# A power cut leaves the database lock naming a process number another program now has.
lock="$root/database/postmaster.pid"
cp "$lock" "$HOME/lock"
"$pkg/desktop" stop
sleep 600 &
other=$!
{ echo "$other"; tail -n +2 "$HOME/lock"; } > "$lock"
"$pkg/desktop" start
query 'SELECT 1' > /dev/null
"$pkg/desktop" stop
kill "$other"

# Another program answering on the port is not Beatgrid.
/usr/bin/python3 -m http.server "$BEATGRID_MAC_PORT" --bind 127.0.0.1 > /dev/null 2>&1 &
other=$!
curl -fsS --retry 20 --retry-connrefused --retry-delay 1 "http://127.0.0.1:$BEATGRID_MAC_PORT/" -o /dev/null
if "$pkg/desktop" start 2> "$HOME/busy.log"; then
  echo 'start took another program for Beatgrid' >&2
  kill "$other"
  exit 1
fi
grep -q "porta $BEATGRID_MAC_PORT" "$HOME/busy.log"
test ! -e "$lock"
kill -0 "$other"
kill "$other"
"$pkg/desktop" stop

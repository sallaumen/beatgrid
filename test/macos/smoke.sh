#!/bin/bash
# Only runs with a disposable HOME and a packaged release. No user data or provider calls.
set -euo pipefail
: "${1:?path to a packaged release}"
pkg=$(cd "$1" && pwd -P)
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
grep -q saved "$root/.env"
grep -q keep "$HOME/Music/Beatgrid/_Inbox/probe"
test -s "$root/previous.dump"
test "$(query "SELECT description FROM genre_folders WHERE key = 'mpb'")" = 'keep me'
"${tools[0]}/pg_restore" --list "$root/previous.dump" > "$HOME/backup.txt"
grep -q 'TABLE DATA public genre_folders' "$HOME/backup.txt"
"$pkg/desktop" stop

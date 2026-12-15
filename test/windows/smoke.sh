#!/bin/bash
# Run inside a disposable copy of the WSL image with the release mounted at /bundle.
set -euo pipefail
trap 'tail -n 40 "$HOME/server.log" "$HOME/postgres.log" 2>/dev/null || true' ERR
cd /bundle
beatgrid install windows-1
curl -fsS http://127.0.0.1:4317/ > "$HOME/home.html"
grep -q 'data-phx-main' "$HOME/home.html"
test -d "$HOME/Music/DJ/_Inbox"
test -s "$HOME/.env"
printf 'original' > "$HOME/Music/DJ/_Inbox/probe"
cp "$HOME/.env" "$HOME/before"
beatgrid stop
beatgrid start
# Failed staging cannot displace the working version.
if (cd "$HOME"; beatgrid install windows-2); then exit 1; fi
curl -fsS http://127.0.0.1:4317/ >/dev/null
beatgrid install windows-2
cmp "$HOME/.env" "$HOME/before"
grep -q original "$HOME/Music/DJ/_Inbox/probe"
test -s "$HOME/backups/windows-1.dump"
test "$(readlink "$HOME/current")" = "windows-2"
beatgrid stop

#!/bin/bash
# Run the actual launcher in a disposable HOME. Even a regression reaches only doubles.
set -euo pipefail
launcher=${1:?launcher}
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox/Ação [1]"
state="$HOME/.beatgrid-mac"
package="$state/mac-1"
mkdir -p "$package/bin"
cp "$launcher" "$package/desktop"
echo fixture > "$package/runtime.lock"
key=$(shasum -a 256 "$package/runtime.lock" | cut -c1-16)
tools="$state/tools-$key"
mkdir -p "$tools/bin"
touch "$tools/.ready"
cat > "$sandbox/inert" <<'SH'
#!/bin/bash
echo "${0##*/}" >> "$HOME/called"
exit 88
SH
chmod +x "$sandbox/inert"
for program in ffmpeg ffprobe postgres initdb pg_ctl pg_dump pg_restore python3 yt-dlp; do
  cp "$sandbox/inert" "$tools/bin/$program"
done
cp "$sandbox/inert" "$package/micromamba"
cp "$sandbox/inert" "$package/bin/beatgrid"

# Reserve no port. Only test failure paths, with an unused port on loopback.
export BEATGRID_MAC_PORT=0
failures=0
refuse() {
  local mode=$1 message=$2
  rm -f "$HOME/called"
  if /bin/bash "$package/desktop" "$mode" 2>"$sandbox/error" ||
    ! grep -qF "$message" "$sandbox/error" || [[ -e "$HOME/called" ]]; then
    echo "$mode did not stop before using tools ($message)" >&2
    failures=$((failures+1))
  fi
}

# A failed generator may still write a partial secret. A retry must generate
# it again, not reuse the previous stdout just because it was nonempty.
cat > "$tools/bin/openssl" <<'SCRIPT'
#!/bin/bash
printf partial
exit 1
SCRIPT
chmod +x "$tools/bin/openssl"
if /bin/bash "$package/desktop" install; then exit 1; fi
if [[ -s $state/database.key || -s $state/session.key ]]; then
  echo "accepted a partial key" >&2
  failures=$((failures+1))
fi
printf '#!/bin/bash\nprintf short\n' > "$tools/bin/openssl"
if /bin/bash "$package/desktop" install 2>"$sandbox/error"; then exit 1; fi
test ! -e "$state/database.key"
test ! -e "$state/session.key"
rm "$tools/bin/openssl"

# Even an interrupted initdb can have written PG_VERSION. It must not
# appear to be the current cluster on the next install.
cat > "$tools/bin/initdb" <<'SCRIPT'
#!/bin/bash
echo initdb >> "$HOME/called"
mkdir -p "$PGDATA"
echo 16 > "$PGDATA/PG_VERSION"
exit 88
SCRIPT
rm -f "$HOME/called"
for attempt in 1 2; do
  if /bin/bash "$package/desktop" install; then exit 1; fi
done
if [[ -e $state/database || $(cat "$HOME/called") != $'initdb\ninitdb' ]]; then
  echo "an interrupted database initialization blocked the retry" >&2
  exit 1
fi
printf '#!/bin/bash\nexit 0\n' > "$tools/bin/initdb"
if /bin/bash "$package/desktop" install 2>"$sandbox/error"; then exit 1; fi
test ! -e "$state/database"
cp "$sandbox/inert" "$tools/bin/initdb"
rm "$HOME/called"

# A brand new install reaches the inert initdb.
if /bin/bash "$package/desktop" install; then exit 1; fi
grep -qx initdb "$HOME/called"
for marker in seeded installed previous.dump; do
  echo preserved > "$state/$marker"
  for action in prepare start install; do
    refuse "$action" "banco de dados"
    grep -qx preserved "$state/$marker"
  done
  rm "$state/$marker"
done

mkdir -p "$state/database"
echo 16 > "$state/database/PG_VERSION"
rm "$state/database.key"
for action in prepare start install; do
  refuse "$action" "database.key"
  if [[ -e "$state/database.key" ]]; then
    echo "overwrote the missing key" >&2
    failures=$((failures+1))
    rm "$state/database.key"
  fi
done

# A nominally successful but unreadable archive must leave the previous dump intact.
echo fixture > "$state/database.key"
echo preserved > "$state/previous.dump"
cat > "$tools/bin/pg_dump" <<'SH'
#!/bin/bash
[[ $1 == -Fc && $2 == -f ]] || exit 2
printf truncated > "$3"
SH
cat > "$tools/bin/pg_restore" <<'SH'
#!/bin/bash
[[ $# == 3 && $1 == --exit-on-error && $2 == --file=/dev/null && -s $3 ]] || exit 2
echo checked > "$HOME/validation"
exit 1
SH
printf '#!/bin/sh\nexit 0\n' > "$tools/bin/pg_ctl"
# Only the Swift launcher writes the installed release marker. A user
# restoring the folder can easily overlook the empty seeded flag.
for marker in seeded installed; do
  echo fixture > "$state/$marker"
  rm -f "$HOME/validation"
  rm -f "$HOME/called"
  if /bin/bash "$package/desktop" install 2>"$sandbox/error"; then exit 1; fi
  if ! grep -qx preserved "$state/previous.dump"; then
    echo "an invalid backup replaced the previous archive" >&2
    exit 1
  fi
  if [[ -e $HOME/called || ! -s $HOME/validation ]]; then
    echo "marker $marker failed to guard the upgrade with a verified backup" >&2
    exit 1
  fi
  rm "$state/$marker"
done

# Preparing an update must fail before the launcher stops the current version.
echo fixture > "$state/database.key"
rm -f "$HOME/called"
/bin/bash "$package/desktop" prepare
test ! -e "$HOME/called"
for binary in ffprobe pg_restore; do
  mv "$tools/bin/$binary" "$sandbox/$binary"
  for action in prepare start install; do
    refuse "$action" "$binary"
  done
  mv "$sandbox/$binary" "$tools/bin/$binary"
done

# A failed health check may belong to a server that was already running.
# Only a disposable process and local programs participate in this test.
for program in pg_ctl sleep; do
  printf '#!/bin/sh\nexit 0\n' > "$tools/bin/$program"
done
cat > "$tools/bin/curl" <<'SH'
#!/bin/sh
echo probe >> "$HOME/probes"
exit 1
SH
chmod +x "$tools/bin/curl" "$tools/bin/sleep"
ln -s /bin/sleep "$package/erts-fixture"
"$package/erts-fixture" 120 &
owner=$!
trap 'kill "$owner" 2>/dev/null || true; wait "$owner" 2>/dev/null || true; rm -rf "$sandbox"' EXIT
echo "$owner" > "$state/server.pid"
if /bin/bash "$package/desktop" start; then
  echo "a failed probe reported success" >&2
  exit 1
fi
test "$(wc -l < "$HOME/probes")" -eq 90
if ! kill -0 "$owner" 2>/dev/null; then
  echo "a second launch stopped an existing server" >&2
  exit 1
fi

# Explicit shutdown still belongs to the menu.
/bin/bash "$package/desktop" stop
if kill -0 "$owner" 2>/dev/null; then
  echo "explicit stop left the server running" >&2
  exit 1
fi
wait "$owner" 2>/dev/null || true
trap 'rm -rf "$sandbox"' EXIT

exit "$failures"

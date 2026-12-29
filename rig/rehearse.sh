#!/bin/bash
# On a disposable GitHub runner: 1. installs today's app from nothing, 2. installs the published
# mac-4 from GitHub, fills it as a person would and updates it. Nothing is published: the app under
# rehearsal asks a server on this machine for its versions.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo "only on a disposable runner" >&2; exit 1; }
repo=$PWD; rig=$repo/rig; out=$rig/out; mkdir -p "$out"
arch=$(uname -m); state=$HOME/.beatgrid-mac; music=$HOME/Music/Beatgrid
say() { echo "== $(date +%T) $*"; }
test ! -e "$state"; test ! -e "$music"
trap 'say "PAROU"; screencapture -x "$out/failed-screen.png" || true; tail -n 40 "$state/installation.log" "$state/server.log" 2>/dev/null || true' ERR
press() { say "diálogo: $(osascript "$rig/press.applescript" "$1" "${2:-60}")"; }
menu() { say "menu: $(osascript "$rig/menu.applescript" "$1")"; }
installed() { for _ in $(seq "${2:-900}"); do [[ $(cat "$state/installed" 2>/dev/null) == "$1" ]] && return 0; sleep 1; done; return 1; }
up() { for _ in $(seq 120); do curl -fsS -o /dev/null http://localhost:4317/ 2>/dev/null && return 0; sleep 1; done; return 1; }
query() { PGPASSWORD=$(cat "$state/database.key") "$(echo "$state"/tools-*/bin/psql)" -XAt -v ON_ERROR_STOP=1 -U beatgrid -h 127.0.0.1 -p 55437 -d postgres -c "$1"; }
drained() { for _ in $(seq 600); do [[ $(query "SELECT count(*) FROM oban_jobs WHERE state IN ('available','executing','scheduled','retryable')") == 0 ]] && return 0; sleep 1; done; query "SELECT worker, state, count(*), max(errors[1]::text) FROM oban_jobs WHERE state IN ('available','executing','scheduled','retryable') GROUP BY 1,2"; return 0; }
rows() { mkdir -p "$1"; for t in $(query "SELECT c.table_name FROM information_schema.columns c JOIN information_schema.tables t USING (table_schema, table_name) WHERE table_schema='public' AND column_name='id' AND table_type='BASE TABLE' AND table_name NOT LIKE 'oban%'"); do query "SELECT to_jsonb(t) FROM \"$t\" t ORDER BY id" > "$1/$t.json"; done; }
files() { (cd "$music" && find . -type f ! -name .DS_Store -print0 | sort -z | xargs -0 shasum -a 256); }
drive() { node "$rig/drive.mjs" "$1" "$2" "$out"; }

# An app that asks this machine instead of GitHub. Only the two addresses change.
app() { # <commit> <destination>
  local d; d=$(mktemp -d); mkdir -p "$d/Beatgrid.app/Contents/MacOS" "$d/Beatgrid.app/Contents/Resources"
  for f in main Update; do git show "$1:macos/$f.swift" > "$d/$f.swift"; done
  git show "$1:macos/Info.plist" > "$d/Beatgrid.app/Contents/Info.plist"
  sed -i '' -e 's#https://api.github.com/#http://localhost:8099/#' -e 's#https://github.com/\\(repo)/releases#http://localhost:8099/\\(repo)/releases#' "$d/main.swift"
  [[ $(grep -c 'http://localhost:8099/' "$d/main.swift") == 2 ]]
  plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$d/Beatgrid.app/Contents/Info.plist"
  swiftc -O -target "$arch-apple-macosx15.0" "$d/Update.swift" "$d/main.swift" -o "$d/Beatgrid.app/Contents/MacOS/Beatgrid"
  codesign --force --sign - "$d/Beatgrid.app"; rm -rf "$2"; ditto "$d/Beatgrid.app" "$2"
}
offer() { # <tag> <package>
  local dir=$RUNNER_TEMP/versions/repos/sallaumen/beatgrid/releases; mkdir -p "$dir" "$RUNNER_TEMP/versions/sallaumen/beatgrid/releases/download/$1"
  cp "$2" "$RUNNER_TEMP/versions/sallaumen/beatgrid/releases/download/$1/beatgrid-$arch.tar.gz"
  printf '{"tag_name":"%s","assets":[{"name":"beatgrid-%s.tar.gz","digest":"sha256:%s"}]}' "$1" "$arch" "$(shasum -a 256 "$2" | cut -d' ' -f1)" > "$dir/latest"
}
mkdir -p "$RUNNER_TEMP/versions"; python3 -m http.server 8099 --bind 127.0.0.1 --directory "$RUNNER_TEMP/versions" > "$out/versions.log" 2>&1 &
today=$RUNNER_TEMP/pkg/beatgrid-$arch.tar.gz; ls -la "$today"

say "O APP DE MAC DE HOJE COMPILA PARA OS DOIS CHIPS"
bash macos/launcher.sh "$RUNNER_TEMP/Beatgrid-Mac.zip" 2>&1 | tail -3
mkdir "$RUNNER_TEMP/zip"; ditto -x -k "$RUNNER_TEMP/Beatgrid-Mac.zip" "$RUNNER_TEMP/zip"
xattr -w com.apple.quarantine "0083;00000000;Safari;" "$RUNNER_TEMP/zip/Beatgrid.app"
say "Gatekeeper com o ZIP baixado: $(spctl -a -vv "$RUNNER_TEMP/zip/Beatgrid.app" 2>&1 | tr '\n' ' ' || true)"

say "1. DO ZERO, VERSÃO DE HOJE"
app HEAD /Applications/Beatgrid.app; offer mac-9 "$today"
t=$(date +%s); open /Applications/Beatgrid.app; press Instalar 60; installed mac-9; up; say "instalou em $(( $(date +%s) - t ))s"
tools=$(echo "$state"/tools-*/bin); for i in 1 2 3 4; do d=$RUNNER_TEMP/$([[ $i == 4 ]] && echo four || echo three); mkdir -p "$d" "$RUNNER_TEMP/four"
  "$tools/ffmpeg" -v error -y -f lavfi -i "sine=frequency=$((180+40*i)):duration=60" -f lavfi -i "anoisesrc=d=60:a=0.2:seed=$i" -filter_complex "[1]volume='lt(mod(t,0.5),0.06)':eval=frame[k];[0][k]amix=inputs=2:normalize=0" -metadata title="Música $i" -metadata artist="Artista $i" -b:a 192k "$d/Artista $i - Música $i.mp3"; done
cp "$RUNNER_TEMP"/three/*.mp3 "$RUNNER_TEMP/four/"; ls "$RUNNER_TEMP/three" "$RUNNER_TEMP/four"
osascript -e 'tell application "System Events" to name of every process whose background only is false' || true
menu list || true
drive fresh "$RUNNER_TEMP/three"; drained; files | sed 's/^/  /' | cut -c1-20,68-160
menu "Encerrar Beatgrid"; press Encerrar 30; for _ in $(seq 60); do pgrep -x Beatgrid >/dev/null || break; sleep 1; done; ! curl -fsS -o /dev/null --max-time 3 http://localhost:4317/ 2>/dev/null; say "encerrou"
open /Applications/Beatgrid.app; up; say "reabriu sem perguntar nada"
"$state/mac-9/desktop" stop; pkill -x Beatgrid || true; sleep 2
mv "$state" "$RUNNER_TEMP/first-state"; mv "$music" "$RUNNER_TEMP/first-music"

say "2. MAC-4, O QUE A PESSOA BAIXA HOJE PELO README"
curl -fsSL --retry 3 https://github.com/sallaumen/beatgrid/releases/latest/download/Beatgrid-Mac.zip -o "$RUNNER_TEMP/published.zip"
rm -rf /Applications/Beatgrid.app; ditto -x -k "$RUNNER_TEMP/published.zip" /Applications
t=$(date +%s); open /Applications/Beatgrid.app; press Instalar 60
for _ in $(seq 900); do
  [[ $(cat "$state/installed" 2>/dev/null) == mac-4 ]] && break
  if said=$(osascript "$rig/press.applescript" OK 1 2>/dev/null); then
    say "o app publicado respondeu: $said"
    say "consulta da versão no GitHub: $(curl -sS -o /dev/null -D - https://api.github.com/repos/sallaumen/beatgrid/releases/latest | tr -d '\r' | grep -iE '^HTTP|ratelimit-(limit|remaining)' | tr '\n' ' ')"
    # The runner shares its address and its hourly allowance with strangers. The published package
    # comes from GitHub all the same, checked by its digest. Only the question goes to this machine.
    pkill -x Beatgrid || true; sleep 2; ls -A "$state"
    curl -fsSL --retry 3 "https://github.com/sallaumen/beatgrid/releases/download/mac-4/beatgrid-$arch.tar.gz" -o "$RUNNER_TEMP/mac-4.tar.gz"
    [[ $arch == arm64 ]] && sha=1ea5f955a99957cd99d9e61eca9bd7216e3ce87e19a6af349577bd6890c9df96 || sha=d4fda72a5d0d20fa71c72092524321e3f364a7d5a5c16a9142dba9859b24e3e5
    echo "$sha  $RUNNER_TEMP/mac-4.tar.gz" | shasum -a 256 -c -
    app b4627ccf /Applications/Beatgrid.app; offer mac-4 "$RUNNER_TEMP/mac-4.tar.gz"
    t=$(date +%s); open /Applications/Beatgrid.app; press Instalar 60; installed mac-4; break
  fi
  sleep 1
done
installed mac-4 5; up; say "mac-4 publicado instalou em $(( $(date +%s) - t ))s"
drive old "$RUNNER_TEMP/four"; drained
printf '\n# guardado\nBEATGRID_WHISPER_MODEL=/caminho/do/modelo.bin\n' >> "$state/.env"
rows "$out/rows-before"; files > "$out/files-before.txt"; shasum -a 256 "$state/.env" "$state/database.key" "$state/session.key" > "$out/keys-before.txt"
menu "Encerrar Beatgrid"; press Encerrar 30; for _ in $(seq 60); do pgrep -x Beatgrid >/dev/null || break; sleep 1; done

say "3. ATUALIZAÇÃO QUE FALHA: a pessoa volta para o mac-4"
app b4627ccf /Applications/Beatgrid.app
broken=$RUNNER_TEMP/broken; mkdir "$broken"; tar -xzf "$today" -C "$broken"; printf '#!/bin/bash\nexit 1\n' > "$broken/bin/beatgrid"; tar -czf "$RUNNER_TEMP/broken.tar.gz" -C "$broken" .
offer mac-5 "$RUNNER_TEMP/broken.tar.gz"
open /Applications/Beatgrid.app; up; menu "Verificar atualizações…"; press "Atualizar agora" 60; press OK 600; up
test "$(cat "$state/installed")" = mac-4; say "seguiu na mac-4, tocando"

say "4. ATUALIZAÇÃO DO MAC-4 PARA HOJE, PELO MENU"
offer mac-6 "$today"; t=$(date +%s)
menu "Verificar atualizações…"; press "Atualizar agora" 60; installed mac-6; up; say "atualizou em $(( $(date +%s) - t ))s"
rows "$out/rows-after"; files > "$out/files-after.txt"
say "banco, logo depois"; python3 "$rig/compare.py" "$out/rows-before" "$out/rows-after"
diff "$out/files-before.txt" "$out/files-after.txt" && say "arquivos de música idênticos"
shasum -c "$out/keys-before.txt"
"$(echo "$state"/tools-*/bin/pg_restore)" --list "$state/previous.dump" | grep -c 'TABLE DATA'; ls -la "$state"
drive after "$RUNNER_TEMP/four"; diff "$out/browser-before.json" "$out/browser-after.json" && say "preferências do navegador idênticas" || say "preferências do navegador: diferenças acima"
drained; rows "$out/rows-later"; say "banco, com a fila vazia"; python3 "$rig/compare.py" "$out/rows-before" "$out/rows-later"

say "5. O MAC-4 AINDA ABRE O BANCO JÁ MIGRADO"
"$state/mac-6/desktop" stop; "$state/mac-4/desktop" start; up; drive oldagain "$RUNNER_TEMP/four" || say "o mac-4 não fez tudo no banco novo"
"$state/mac-4/desktop" stop; "$state/mac-6/desktop" start; up
say "TUDO CERTO"

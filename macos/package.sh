#!/bin/bash
set -euo pipefail
arch=$(uname -m)
case "$arch" in
  arm64) platform=osx-arm64; sha=c547639f5caf742236641c362746abb4a3505774753ecd08fe341643670c4c01 ;;
  x86_64) platform=osx-64; sha=8421462a1ef1df9f7acd114f9e2a24c1332ce4f4e29f44465b4acb44e2755172 ;;
  *) exit 1 ;;
esac

dest="$RUNNER_TEMP/beatgrid"
export MIX_ENV=prod
mix deps.get --only prod --check-locked
mix compile --warnings-as-errors
mix assets.deploy
mix release --path "$dest"
cp macos/desktop "$dest/"
cp "macos/$arch.lock" "$dest/runtime.lock"
# Include the package manager and its license, not the third-party audio/database packages.
curl -fsSL --retry 3 "https://github.com/mamba-org/micromamba-releases/releases/download/2.10.0-0/micromamba-$platform" -o "$dest/micromamba"
echo "$sha  $dest/micromamba" | shasum -a 256 -c -
chmod +x "$dest/micromamba"
cp macos/MAMBA-LICENSE "$dest/"
cp LICENSE "$dest/"
tar -czf "beatgrid-$arch.tar.gz" -C "$dest" .
bash test/macos/smoke.sh "$dest"

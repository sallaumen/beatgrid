#!/bin/bash
set -euo pipefail
dir=$(mktemp -d)
app="$dir/Beatgrid.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc macos/Update.swift test/macos/main.swift -o "$dir/check"
"$dir/check"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macosx15.0" macos/Update.swift macos/main.swift -o "$dir/$arch"
done
lipo -create "$dir/arm64" "$dir/x86_64" -output "$app/Contents/MacOS/Beatgrid"
lipo "$app/Contents/MacOS/Beatgrid" -verify_arch x86_64 arm64
# The existing favicon is a 64px PNG. Wrap it as a 32pt Retina ICNS element.
python3 - "$app/Contents/Resources/Beatgrid.icns" <<'PYTHON'
import pathlib, struct, sys
png = pathlib.Path("priv/static/favicon.ico").read_bytes()
assert png.startswith(b"\x89PNG") and struct.unpack(">II", png[16:24]) == (64, 64)
header = struct.pack(">4sI4sI", b"icns", len(png) + 16, b"ic12", len(png) + 8)
pathlib.Path(sys.argv[1]).write_bytes(header + png)
PYTHON
cp macos/Info.plist "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "${1:-Beatgrid-Mac.zip}"

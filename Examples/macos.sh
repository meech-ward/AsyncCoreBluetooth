#!/bin/bash
# Package the local macOS example without requesting access to Bluetooth.
set -euo pipefail
cd "$(dirname "$0")"
if [[ -n ${1:-} ]]; then
  bin=$1
else
  swift build -j 2 -c release
  bin=$(swift build -c release --show-bin-path)
fi
app=$(mktemp -d "$bin/Local.XXXXXXXX")/PulseJournal.app
exe="$app/Contents/MacOS/PulseJournal"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
cp Metadata/PulseJournal.plist "$app/Contents/Info.plist"
cp "$bin/PulseJournal" "$exe"
plutil -lint "$app/Contents/Info.plist" >/dev/null
# Newer Swift Collections releases can require a compatibility library on macOS 15.
xcrun swift-stdlib-tool --copy --platform macosx --scan-executable "$exe" \
  --destination "$app/Contents/Frameworks"
for library in "$app"/Contents/Frameworks/*.dylib; do
  [[ -f "$library" ]] && codesign --force --sign - "$library"
done
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
echo "$app"
echo "$bin/temperature-log"

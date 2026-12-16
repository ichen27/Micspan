#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
name="$(plutil -extract CFBundleName raw Resources/Info.plist)"
out="$PWD/out"
app="$out/$name.app"
swift build -c release -Xswiftc -warnings-as-errors
bin="$(swift build -c release --show-bin-path)/MicRelay"
mkdir -p "$out"
scratch="$(mktemp -d "$out/.app.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/$name.app"
mkdir -p "$bundle/Contents/"{MacOS,Resources}
cp "$bin" "$bundle/Contents/MacOS/MicRelay"
cp Resources/Info.plist "$bundle/Contents/"
cp Resources/Relay.icns LICENSE Driver/LICENSE-Telemic.txt "$bundle/Contents/Resources/"
codesign --force --timestamp=none --sign "${SIGN_ID:--}" "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "$app" ]]; then
  [[ ! -L "$app" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == com.ichen27.MicRelay ]]
  mv "$app" "$scratch/old.app"
fi
mv "$bundle" "$app"
bash scripts/build-driver.sh "$out"
cp scripts/{install,uninstall}-driver.sh "$out/"
echo "Built $app"

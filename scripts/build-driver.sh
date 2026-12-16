#!/bin/bash
set -euo pipefail
if [[ $# != 1 || -z "$1" ]]; then echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; fi
source_dir="$(cd "$(dirname "$0")/../Driver" && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd)"
bundle="$out/MicRelay.driver"
if [[ -L "$bundle" ]]; then echo "Refusing output symlink" >&2; exit 1; fi
tmp="$(mktemp -d "$out/.build-driver.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
driver="$tmp/MicRelay.driver"
mkdir -p "$driver/Contents/MacOS" "$driver/Contents/Resources"
cp "$source_dir/Info.plist" "$driver/Contents/"
cp "$source_dir/LICENSE-Telemic.txt" "$driver/Contents/Resources/"
xcrun clang -O2 -Wall -Wextra -Werror -std=c11 -arch arm64 -arch x86_64 \
  -mmacosx-version-min=14.0 -fvisibility=hidden -bundle \
  -framework CoreAudio -framework CoreFoundation \
  -o "$driver/Contents/MacOS/MicRelay" "$source_dir/MicRelay.c"
codesign --force --timestamp=none --sign "${SIGN_ID:--}" "$driver"
codesign --verify --strict "$driver"
if [[ -e "$bundle" ]]; then
  [[ "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" == com.ichen27.MicRelay.driver ]] ||
    { echo "Unrecognized existing driver in output directory" >&2; exit 1; }
  mv "$bundle" "$tmp/old.driver"
fi
mv "$driver" "$bundle"
echo "Built $bundle"

#!/bin/bash
# Removes only the known MicRelay bundle. Audio will briefly stop.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $# == 0 ]] || { echo "Usage: $0" >&2; exit 2; }
base=/Library/Audio/Plug-Ins
target="$base/HAL/MicRelay.driver"
if [[ ! -e "$target" && ! -L "$target" ]]; then echo "Driver already absent."; exit 0; fi
if [[ "$(cd "$base/HAL" && pwd -P)" != "$base/HAL" || -L "$target" || ! -d "$target" ||
      "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" != com.ichen27.MicRelay.driver ]]; then
  echo "Refusing to remove an unrecognized driver or unsafe path." >&2
  exit 1
fi
if [[ $EUID != 0 ]]; then
  echo "Removing MicRelay.driver restarts Core Audio. Audio will briefly stop." >&2
  exec /usr/bin/sudo /bin/bash "$0"
fi
tmp="$(mktemp -d "$base/.MicRelay.XXXXXX")"
mv "$target" "$tmp/MicRelay.driver"
rm -rf "$tmp"
if ! killall -TERM coreaudiod; then
  echo "Removed driver. Restart macOS to finish unloading it." >&2
else
  echo "Removed $target and requested Core Audio restart."
fi

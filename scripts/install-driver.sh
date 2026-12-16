#!/bin/bash
# Install only a bundle you built yourself. An ad-hoc signature verifies
# integrity, not the identity of its publisher. Audio will briefly stop.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022
die() { echo "$*" >&2; exit 1; }
[[ $# == 1 && -d "$1" && ! -L "$1" ]] || die "Usage: $0 PATH_TO_MicRelay.driver"
source_bundle="$(cd "$1" && pwd -P)"
[[ "${source_bundle##*/}" == MicRelay.driver ]] || die "Expected MicRelay.driver"
identifier=com.ichen27.MicRelay.driver
check_bundle() {
  [[ -d "$1" && ! -L "$1" ]] || die "Unsafe driver path"
  [[ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" == "$identifier" ]] ||
    die "Unexpected bundle identifier"
  [[ "$(plutil -extract CFBundleExecutable raw "$1/Contents/Info.plist")" == MicRelay ]] ||
    die "Unexpected driver executable"
  codesign --verify --strict "$1"
}
check_bundle "$source_bundle"
if [[ $EUID != 0 ]]; then
  echo "Installing MicRelay.driver restarts Core Audio. Audio will briefly stop." >&2
  exec /usr/bin/sudo /bin/bash "$0" "$source_bundle"
fi

base=/Library/Audio/Plug-Ins
target="$base/HAL/MicRelay.driver"
[[ "$(cd "$base/HAL" && pwd -P)" == "$base/HAL" && ! -L "$target" ]] || die "Unsafe HAL path"
if [[ -e "$target" ]]; then check_bundle "$target"; fi
# Use a root-owned staging area outside HAL on the same volume. Install only
# known files with explicit permissions, then check the staged signature.
tmp="$(mktemp -d "$base/.MicRelay.XXXXXX")"
candidate="$tmp/MicRelay.driver"
cleanup() {
  if [[ -d "$tmp/old.driver" && ! -e "$target" ]]; then mv "$tmp/old.driver" "$target" || return 1; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$candidate/Contents/"{MacOS,Resources,_CodeSignature}
for file in Info.plist Resources/LICENSE-Telemic.txt _CodeSignature/CodeResources MacOS/MicRelay; do
  src="$source_bundle/Contents/$file"
  [[ -f "$src" && ! -L "$src" ]] || die "Missing or invalid $file"
  mode=644
  if [[ "$file" == MacOS/MicRelay ]]; then mode=755; fi
  install -o root -g wheel -m "$mode" "$src" "$candidate/Contents/$file"
done
check_bundle "$candidate"
if [[ -d "$target" ]]; then mv "$target" "$tmp/old.driver"; fi
mv "$candidate" "$target"
if ! killall -TERM coreaudiod; then
  echo "Driver installed. Restart macOS before using the new microphone." >&2
else
  echo "Installed $target and requested Core Audio restart."
fi

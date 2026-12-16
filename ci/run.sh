#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for script in scripts/*.sh Driver/test.sh; do bash -n "$script"; done
plutil -lint Resources/Info.plist Driver/Info.plist
swift test -Xswiftc -warnings-as-errors
bash Driver/test.sh
bash scripts/build.sh

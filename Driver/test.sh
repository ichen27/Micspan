#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun clang -Wall -Wextra -Werror -std=c11 -O2 -framework CoreAudio \
  -framework CoreFoundation test.c -o "$work/test"
"$work/test"

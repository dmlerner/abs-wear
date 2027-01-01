#!/usr/bin/env bash
# Build the tsnet bridge AAR (android/tsnet) for the abs_wear fork.
# Output (outside Drive, on the NVMe not /zfs): ~/.local/share/booksync/build/tsbridge/tsbridge.aar; build-abs-wear.sh copies it
# into the build tree's android/app/libs. Targets: android/arm (Pixel Watch) + android/amd64 (emulator).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/../../booksync/tools/goenv.sh"
OUT="$HOME/.local/share/booksync/build/tsbridge"
mkdir -p "$OUT"
cd "$HERE/android/tsnet"
go mod download
gomobile bind -target=android/arm,android/amd64 -androidapi 30 -javapkg dev.koit.booksync \
  -ldflags='-s -w' -trimpath -o "$OUT/tsbridge.aar" .
ls -l "$OUT/tsbridge.aar"

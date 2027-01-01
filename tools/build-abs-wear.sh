#!/usr/bin/env bash
# Build the booksync abs_wear fork outside Drive (build output must not sync).
# Usage: tools/build-abs-wear.sh [armv7|x64|all]   (default armv7 = the Pixel Watch, 32-bit)
# Built on the NVMe, never on /zfs: building there wakes the HDDs.
# Output: ~/.local/share/booksync/apks/abs_wear-fork/abs_wear-booksync-<ver>-<abi>.apk
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE"
WORK="$HOME/.local/share/booksync/build/abs_wear-fork"
OUT="$HOME/.local/share/booksync/apks/abs_wear-fork"
FLUTTER="$HOME/.local/share/flutter-sdk/flutter/bin/flutter"   # pinned 3.47.9 = upstream CI
export ANDROID_HOME="$HOME/Android/Sdk" ANDROID_SDK_ROOT="$HOME/Android/Sdk"
case "${1:-armv7}" in
  armv7) PLATFORMS=android-arm ;;
  x64)   PLATFORMS=android-x64 ;;
  all)   PLATFORMS=android-arm,android-x64 ;;
  *) echo "usage: $0 [armv7|x64|all]" >&2; exit 2 ;;
esac
mkdir -p "$WORK" "$OUT"
rsync -a --delete --exclude build/ --exclude .dart_tool/ --exclude android/.gradle/ \
  --exclude android/local.properties --filter='P build/' --filter='P .dart_tool/' \
  --filter='P android/.gradle/' --filter='P android/local.properties' "$SRC/" "$WORK/"
# The tsnet bridge AAR (tools/build-tsbridge.sh), kept out of Drive.
AAR="$HOME/.local/share/booksync/build/tsbridge/tsbridge.aar"
[ -f "$AAR" ] || "$HERE/tools/build-tsbridge.sh"
mkdir -p "$WORK/android/app/libs" && cp "$AAR" "$WORK/android/app/libs/"
cd "$WORK"
"$FLUTTER" pub get >/dev/null
# Only copy what this run built: build/ keeps other ABIs' older APKs.
STAMP=$(mktemp); trap 'command rm -f "$STAMP"' EXIT
"$FLUTTER" build apk --release --flavor production --split-per-abi --target-platform "$PLATFORMS" -t lib/main_production.dart
VER=$(grep '^version:' pubspec.yaml | awk '{print $2}')
for f in build/app/outputs/flutter-apk/app-*-production-release.apk; do
  [ "$f" -nt "$STAMP" ] || continue
  abi=$(basename "$f" | sed -E 's/app-(.*)-production-release.apk/\1/')
  cp "$f" "$OUT/abs_wear-booksync-$VER-$abi.apk"
  echo "$OUT/abs_wear-booksync-$VER-$abi.apk"
done
(cd "$OUT" && sha256sum ./*.apk > SHA256SUMS)

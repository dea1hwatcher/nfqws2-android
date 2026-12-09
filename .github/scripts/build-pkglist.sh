#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
OUT="${1:-build/pkglist}"

D8="$(command -v d8 || true)"
if [ -z "$D8" ]; then
  for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" /usr/local/lib/android/sdk "$HOME/Android/Sdk"; do
    [ -n "$sdk" ] && [ -d "$sdk/build-tools" ] || continue
    D8="$(ls -d "$sdk"/build-tools/*/d8 "$sdk"/build-tools/*/d8.bat 2>/dev/null | sort -V | tail -n 1 || true)"
    [ -n "$D8" ] && break
  done
fi
if [ -z "$D8" ] || { ! [ -x "$D8" ] && [ "${D8##*.}" != "bat" ]; }; then
  echo "d8 not found (Android SDK build-tools required)" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT/classes" "$OUT/dex"

javac --release 8 -Xlint:-options -d "$OUT/classes" $(find java/pkglist -name "*.java")
"$D8" --release --min-api 21 --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')

if command -v zip >/dev/null 2>&1; then
  (cd "$OUT/dex" && touch -d '2000-01-01 00:00:00' classes.dex && zip -q -X -9 ../pkglist.jar classes.dex)
  unzip -l "$OUT/pkglist.jar"
else
  jar cf "$OUT/pkglist.jar" -C "$OUT/dex" classes.dex
  jar tf "$OUT/pkglist.jar"
fi

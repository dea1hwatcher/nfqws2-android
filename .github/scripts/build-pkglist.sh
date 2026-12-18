#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
OUT="${1:-build/pkglist}"

D8="$(command -v d8 || true)"
# D8 needs the platform classes to resolve Java 8 interface methods.
# A standalone d8 on PATH can also point into an SDK without ANDROID_HOME.
sdks=("${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" /usr/local/lib/android/sdk "$HOME/Android/Sdk")
if [ -n "$D8" ]; then
  sdks+=("$(dirname "$D8")/../..")
fi
ANDROID_JAR=""
for sdk in "${sdks[@]}"; do
  [ -n "$sdk" ] && [ -d "$sdk" ] || continue
  if [ -z "$D8" ]; then
    D8="$(ls -d "$sdk"/build-tools/*/d8 "$sdk"/build-tools/*/d8.bat 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
  if [ -z "$ANDROID_JAR" ]; then
    ANDROID_JAR="$(ls -d "$sdk"/platforms/android-[0-9]*/android.jar 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
done
if [ -z "$D8" ] || { ! [ -x "$D8" ] && [ "${D8##*.}" != "bat" ]; }; then
  echo "d8 not found (Android SDK build-tools required)" >&2
  exit 1
fi
if [ ! -f "$ANDROID_JAR" ]; then
  echo "android.jar not found (install an Android SDK platform and set ANDROID_HOME)" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT/classes" "$OUT/dex"

shopt -s globstar
javac --release 8 -Xlint:-options -d "$OUT/classes" java/pkglist/**/*.java
"$D8" --release --lib "$ANDROID_JAR" --min-api 21 --output "$OUT/dex" "$OUT/classes"/**/*.class

if command -v zip >/dev/null 2>&1; then
  (cd "$OUT/dex" && touch -d '2000-01-01 00:00:00' classes.dex && zip -q -X -9 ../pkglist.jar classes.dex)
  unzip -l "$OUT/pkglist.jar"
else
  jar cf "$OUT/pkglist.jar" -C "$OUT/dex" classes.dex
  jar tf "$OUT/pkglist.jar"
fi

#!/bin/zsh
# Build Konijn.app (Release) from the Rust core (core/build-apple.sh) and the
# Swift sources into macos/build/Konijn.app.
#
# Signed with the first "Apple Development" identity when there is one, so
# macOS remembers what the app was allowed (Speech Recognition, say) across
# rebuilds (an ad-hoc signature changes with every build). KONIJN_SIGN picks
# another identity; "-" forces ad-hoc. Without an identity, or if signing fails, the build is
# signed ad-hoc and says why; KONIJN_REQUIRE_SIGNATURE=1 makes that an error.
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${KONIJN_DERIVED_DATA:-build/DerivedData}
mkdir -p build
# The Rust core and its Swift bindings (KonijnKit/Frameworks, Sources/KonijnRust).
../core/build-apple.sh --release
LOG=build/xcodebuild.log
# A failed build must not package the previous build's app.
if ! xcodebuild -project Konijn.xcodeproj -scheme Konijn -configuration Release -derivedDataPath "$DERIVED" build >"$LOG" 2>&1; then
  grep -E "error:" "$LOG" | sort -u || true
  echo "build failed (see macos/$LOG)"
  exit 1
fi
grep -E "BUILD" "$LOG" || true
SRC="$DERIVED/Build/Products/Release/Konijn.app"
[ -d "$SRC" ] || { echo "build failed: no $SRC"; exit 1; }
APP=build/Konijn.app
rm -rf "$APP"
ditto "$SRC" "$APP"
# Help ▸ Konijn Help opens the README.
cp ../README.md "$APP/Contents/Resources/README.md"
IDENTITY=${KONIJN_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')}
WHY=""
if [[ "$IDENTITY" == "-" ]]; then
  WHY="ad-hoc requested (KONIJN_SIGN=-)"
elif [[ -z "$IDENTITY" ]]; then
  WHY="no Apple Development identity in the keychains ($(security list-keychains | tr -d ' "' | tr '\n' ' '))"
elif OUT=$(codesign --force --deep --options runtime --entitlements Config/Konijn.entitlements --sign "$IDENTITY" "$APP" 2>&1); then
  echo "Signed with $IDENTITY"
else
  WHY="signing with $IDENTITY failed: $OUT"
fi
if [[ -n "$WHY" ]]; then
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
  echo "Signed ad-hoc: $WHY"
  if [[ "${KONIJN_REQUIRE_SIGNATURE:-0}" == 1 && "$IDENTITY" != "-" ]]; then
    echo "error: KONIJN_REQUIRE_SIGNATURE is set"
    exit 1
  fi
fi
echo "Built macos/$APP"

#!/bin/zsh
# Build Safire.app (Release) from the Swift sources into macos/build/Safire.app.
#
# Signed with the first "Apple Development" identity when there is one, so
# macOS remembers Reminders/Calendar access across rebuilds (an ad-hoc
# signature changes with every build). SAFIRE_SIGN picks another identity;
# "-" forces ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${SAFIRE_DERIVED_DATA:-build/DerivedData}
mkdir -p build
LOG=build/xcodebuild.log
# A failed build must not package the previous build's app.
if ! xcodebuild -project Safire.xcodeproj -scheme Safire -configuration Release -derivedDataPath "$DERIVED" build >"$LOG" 2>&1; then
  grep -E "error:" "$LOG" | sort -u || true
  echo "build failed (see macos/$LOG)"
  exit 1
fi
grep -E "BUILD" "$LOG" || true
SRC="$DERIVED/Build/Products/Release/Safire.app"
[ -d "$SRC" ] || { echo "build failed: no $SRC"; exit 1; }
APP=build/Safire.app
rm -rf "$APP"
ditto "$SRC" "$APP"
# Help ▸ Safire Help opens the README.
cp ../README.md "$APP/Contents/Resources/README.md"
IDENTITY=${SAFIRE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')}
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]] && codesign --force --deep --options runtime --entitlements Config/Safire.entitlements --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
  echo "Signed with $IDENTITY"
else
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "Built macos/$APP"

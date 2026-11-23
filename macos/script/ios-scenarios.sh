#!/bin/zsh
# Run the editor scenarios iOS can act out, in the iOS app on a simulator
# (on a copy of Tests/EditorVault). Exits 1 if any fails.
#
#   script/ios-scenarios.sh [simulator name]     (default "iPhone 17 Pro")
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=${1:-iPhone 17 Pro}
DERIVED=${KONIJN_IOS_DERIVED_DATA:-build/ios-DerivedData}
mkdir -p build
# The newest runtime's simulator of that name.
UDID=$(xcrun simctl list devices available -j | python3 -c '
import json, sys, re
name = sys.argv[1]
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not m: continue
    version = (int(m.group(1)), int(m.group(2)))
    for d in devices:
        if d["name"] == name and (best is None or version > best[0]): best = (version, d["udid"])
print(best[1] if best else "")
' "$NAME")
[[ -n "$UDID" ]] || { echo "no simulator called $NAME"; exit 1; }
# The Rust core and its Swift bindings; the app links only once the
# xcframework has iOS slices (rustup target add aarch64-apple-ios-sim …).
../core/build-apple.sh
if ! xcodebuild -project Konijn.xcodeproj -scheme "Konijn iOS" -destination "platform=iOS Simulator,id=$UDID" \
     -derivedDataPath "$DERIVED" build > build/ios-xcodebuild.log 2>&1; then
  grep -E "error:" build/ios-xcodebuild.log | sort -u || true
  echo "build failed (see macos/build/ios-xcodebuild.log)"
  exit 1
fi
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b > /dev/null
xcrun simctl install "$UDID" "$DERIVED/Build/Products/Debug-iphonesimulator/Konijn.app"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/konijn-ios-scenarios.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cp -R Tests/EditorVault "$WORK/"
LOG="$WORK/ios.log"
xcrun simctl launch --console --terminate-running-process "$UDID" app.konijn.Konijn \
  --script "$PWD/Tests/editor-scenarios.txt" --vault "$WORK/EditorVault" > "$LOG" 2>&1 || true
grep -E -A2 '^FAIL' "$LOG" || true
SUMMARY=$(grep -E '^SUMMARY' "$LOG" | tail -1 || true)
echo "ios editor: ${SUMMARY:-no summary (the run did not finish)}"
[[ "$SUMMARY" == *" 0 failed"* ]]

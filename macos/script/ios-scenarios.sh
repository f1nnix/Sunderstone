#!/bin/zsh
# Run the iOS app's scripted checks on a simulator, on copies of the
# fixture vaults: the editor scenarios iOS can act out (Tests/EditorVault),
# then the app on the Rust core (Tests/PanesVault: the list, a note opened
# and edited and saved, a change on disk, the panes and a tick in one,
# Quick Open, Today's Note, a Shortcuts capture, the Trash). Exits 1 if any
# fails.
#
#   script/ios-scenarios.sh [simulator name or UDID]     (default "iPhone 17 Pro")
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=${1:-iPhone 17 Pro}
DERIVED=${KONIJN_IOS_DERIVED_DATA:-build/ios-DerivedData}
mkdir -p build
if [[ "$NAME" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
  UDID=$NAME
else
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
fi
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
cp -R Tests/EditorVault Tests/PanesVault "$WORK/"
LOG="$WORK/ios.log"
xcrun simctl launch --console --terminate-running-process "$UDID" app.konijn.Konijn \
  --script "$PWD/Tests/editor-scenarios.txt" --vault "$WORK/EditorVault" --checks "$WORK/PanesVault" > "$LOG" 2>&1 || true
grep -E -A2 '^FAIL' "$LOG" || true
grep -E '^CHECK FAIL' "$LOG" || true
SUMMARY=$(grep -E '^SUMMARY' "$LOG" | tail -1 || true)
CHECKS=$(grep -E '^CHECKS' "$LOG" | tail -1 || true)
echo "ios editor: ${SUMMARY:-no summary (the run did not finish)}"
echo "ios app: ${CHECKS:-no checks line (the run did not finish)}"
[[ "$SUMMARY" == *" 0 failed"* && "$CHECKS" == *" 0 failed" ]]

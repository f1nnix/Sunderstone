#!/bin/zsh
# A notarized Konijn for macOS, built here: a Developer ID archive, sent to
# Apple's notary service through the Apple ID signed in to Xcode (as
# Organizer ▸ Distribute App ▸ Direct Distribution does), stapled, checked
# with Gatekeeper, and zipped in macos/build/release/. (No DMG: the app is
# notarized through Xcode, the DMG would need notarytool credentials of its
# own, and an unnotarized DMG makes Gatekeeper warn.)
#
#   script/release-mac.sh
#
# Needs a "Developer ID Application" certificate in the keychain and an
# Apple ID of that team in Xcode ▸ Settings ▸ Accounts. The build number is
# the commit count (the version is the project's MARKETING_VERSION).
set -euo pipefail
cd "$(dirname "$0")/.."
TEAM=${KONIJN_TEAM:-3YH3YL874B}
OUT=build/release
ARCHIVE=$OUT/Konijn.xcarchive
LOG=$OUT/release.log
rm -rf "$OUT"
mkdir -p "$OUT"
BUILD=$(git rev-list --count HEAD)

echo "Archiving (build $BUILD)…"
if ! xcodebuild -project Konijn.xcodeproj -scheme Konijn -configuration Release -archivePath "$ARCHIVE" \
    -destination 'generic/platform=macOS' \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$TEAM" \
    OTHER_CODE_SIGN_FLAGS=--timestamp CURRENT_PROJECT_VERSION="$BUILD" archive >"$LOG" 2>&1; then
  grep -E "error:" "$LOG" | sort -u || true
  echo "archive failed (see macos/$LOG)"
  exit 1
fi
APP_IN_ARCHIVE="$ARCHIVE/Products/Applications/Konijn.app"
# Help ▸ Konijn Help opens the README (the export signs it with the rest).
cp ../README.md "$APP_IN_ARCHIVE/Contents/Resources/README.md"

cat >"$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>developer-id</string>
	<key>destination</key><string>upload</string>
	<key>teamID</key><string>$TEAM</string>
	<key>signingStyle</key><string>manual</string>
	<key>signingCertificate</key><string>Developer ID Application</string>
</dict>
</plist>
EOF

echo "Signing with Developer ID and sending to the notary service…"
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -exportPath "$OUT/upload" -allowProvisioningUpdates >>"$LOG" 2>&1; then
  grep -E "error|Error" "$LOG" | sort -u | tail -20 || true
  echo "export/upload failed (see macos/$LOG)"
  exit 1
fi

# The notary service takes a few minutes; the notarized app can be fetched
# from the archive once it has answered.
echo "Waiting for the notary service…"
for i in {1..60}; do
  if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT" >>"$LOG" 2>&1; then
    break
  fi
  if (( i == 60 )); then
    echo "not notarized after 30 minutes (see macos/$LOG)"
    exit 1
  fi
  sleep 30
done
APP=$OUT/Konijn.app
[ -d "$APP" ] || { echo "no notarized app in macos/$OUT"; exit 1; }

echo "Checking…"
xcrun stapler validate "$APP"
spctl -a -vv "$APP" 2>&1
codesign --verify --deep --strict "$APP"

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
NAME="Konijn-$VERSION-$BUILD"
ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"
echo "Built macos/$APP"
echo "      macos/$OUT/$NAME.zip"

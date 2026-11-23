#!/bin/zsh
# A notarized Konijn for macOS, built here: a Developer ID archive, sent to
# Apple's notary service through the Apple ID signed in to Xcode (as
# Organizer ▸ Distribute App ▸ Direct Distribution does), stapled, checked
# with Gatekeeper, then a ZIP and a DMG of it in macos/build/release/.
#
#   script/release-mac.sh            # build, notarize, ZIP and DMG
#   script/release-mac.sh --install  # …then put it in /Applications (quitting
#                                    # and reopening Konijn) and the DMG in ~/Documents
#
# Needs a "Developer ID Application" certificate in the keychain and an
# Apple ID of that team in Xcode ▸ Settings ▸ Accounts. The build number is
# the commit count (the version is the project's MARKETING_VERSION).
#
# The app inside the DMG is notarized and stapled; the DMG is signed with
# Developer ID. The DMG itself is notarized too when notarytool has a
# keychain profile (Xcode's account can't notarize a DMG): create one once
# with
#   xcrun notarytool store-credentials konijn-notary --apple-id <you> --team-id 3YH3YL874B
# (an app-specific password from account.apple.com), or name another in
# KONIJN_NOTARY_PROFILE.
set -euo pipefail
cd "$(dirname "$0")/.."
INSTALL=0
[[ "${1:-}" == "--install" ]] && INSTALL=1
PROFILE=${KONIJN_NOTARY_PROFILE:-konijn-notary}
TEAM=${KONIJN_TEAM:-3YH3YL874B}
OUT=build/release
ARCHIVE=$OUT/Konijn.xcarchive
LOG=$OUT/release.log
rm -rf "$OUT"
mkdir -p "$OUT"
BUILD=$(git rev-list --count HEAD)

# The Rust core and its Swift bindings (KonijnKit/Frameworks, Sources/KonijnRust).
../core/build-apple.sh --release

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

echo "Making the DMG…"
DMG=$OUT/$NAME.dmg
STAGE=$OUT/dmg
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Konijn.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Konijn $VERSION" -srcfolder "$STAGE" -fs APFS -format UDZO -ov "$DMG" >>"$LOG" 2>&1
rm -rf "$STAGE"
codesign --sign "Developer ID Application" --timestamp "$DMG"
if xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "Notarizing the DMG (notarytool profile $PROFILE)…"
  xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait >>"$LOG" 2>&1
  xcrun stapler staple "$DMG" >>"$LOG" 2>&1
  spctl -a -t open --context context:primary-signature -vv "$DMG" 2>&1
else
  echo "The DMG is signed; the app in it is notarized. (No notarytool profile \"$PROFILE\" for the DMG itself.)"
fi
echo "Built macos/$APP"
echo "      macos/$OUT/$NAME.zip"
echo "      macos/$DMG"

if (( INSTALL )); then
  echo "Installing in /Applications…"
  # Quit the running copy the way the user would (it saves), and wait for it.
  osascript -e 'tell application id "app.konijn.Konijn" to quit' >/dev/null 2>&1 || true
  for i in {1..50}; do
    pgrep -qf "Konijn.app/Contents/MacOS/Konijn" || break
    sleep 0.2
  done
  rm -rf /Applications/Konijn.app
  ditto "$APP" /Applications/Konijn.app
  codesign --verify --deep --strict /Applications/Konijn.app
  spctl -a -vv /Applications/Konijn.app 2>&1 | head -2
  # konijn://, larch:// and safire:// links open the installed copy.
  LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  find build -name Konijn.app -type d -prune | while read -r copy; do "$LSREGISTER" -u "$copy" 2>/dev/null || true; done
  "$LSREGISTER" -f /Applications/Konijn.app
  cp "$DMG" ~/Documents/
  open /Applications/Konijn.app
  echo "Installed /Applications/Konijn.app ($VERSION, build $BUILD)"
  echo "          ~/Documents/$NAME.dmg"
fi

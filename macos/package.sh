#!/bin/sh
# Builds Sunderstone for the Mac and packs it into a disk image:
#   macos/package.sh        macos/build/dist/Sunderstone-<version>.dmg
#
# The core has to be built first (core/build-apple.sh --release). With
# nothing set, the app is signed for this Mac only. To give it to others:
#
#   MACOS_IDENTITY     a "Developer ID Application" certificate in the
#                      keychain, its name or its hash
#   NOTARY_KEY_FILE    an App Store Connect API key (.p8), and with it
#   NOTARY_KEY_ID      its Key ID and
#   NOTARY_ISSUER_ID   the Issuer ID: the image goes through Apple's notary
#                      service and gets its ticket
#
# BUILD_NUMBER is the build's number, 1 if not given.
set -eu
cd "$(dirname "$0")"

project=Sunderstone/Sunderstone.xcodeproj
version=$(sed -n 's/.*MARKETING_VERSION = \(.*\);/\1/p' $project/project.pbxproj | sort -u)
[ "$(echo "$version" | wc -l)" -eq 1 ] || { echo "error: the configurations have different versions" >&2; exit 1; }

xcodebuild -project $project -scheme Sunderstone -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath build/package \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-1}" -quiet build
app=build/package/Build/Products/Release-maccatalyst/Sunderstone.app

dist=build/dist
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
rm -rf "$dist"
mkdir -p "$dist"
ditto "$app" "$staging/Sunderstone.app"
ln -s /Applications "$staging/Applications"

if [ -n "${MACOS_IDENTITY:-}" ]; then
  # From the inside out. No entitlements: a build of Xcode's own lets a
  # debugger in, and the notary service refuses that.
  for bundle in "$staging"/Sunderstone.app/Contents/Resources/*.bundle; do
    codesign --force --timestamp --options runtime --sign "$MACOS_IDENTITY" "$bundle"
  done
  codesign --force --timestamp --options runtime --sign "$MACOS_IDENTITY" "$staging/Sunderstone.app"
fi
codesign --verify --deep --strict --verbose=2 "$staging/Sunderstone.app"

dmg="$dist/Sunderstone-$version.dmg"
# A busy runner's disk now and then doesn't let the image go.
for attempt in 1 2 3; do
  hdiutil create -quiet -volname Sunderstone -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg" && break
  [ "$attempt" -lt 3 ] || exit 1
  sleep 10
done
[ -z "${MACOS_IDENTITY:-}" ] || codesign --force --timestamp --sign "$MACOS_IDENTITY" "$dmg"

if [ -n "${NOTARY_KEY_FILE:-}" ]; then
  result=$(xcrun notarytool submit "$dmg" --key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
    --wait --timeout 30m --output-format json)
  echo "$result"
  if [ "$(echo "$result" | plutil -extract status raw -o - -)" != Accepted ]; then
    id=$(echo "$result" | plutil -extract id raw -o - -)
    xcrun notarytool log "$id" --key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" >&2
    exit 1
  fi
  # The ticket is fetched over the network, and that fetch drops at times.
  for attempt in 1 2 3 4 5; do
    xcrun stapler staple "$dmg" && break
    [ "$attempt" -lt 5 ] || exit 1
    sleep 30
  done
  # What Gatekeeper says on the Mac that downloads it.
  spctl --assess --type open --context context:primary-signature -vv "$dmg"
fi
echo "macos/$dmg"

#!/bin/sh
# Adds a Mac Catalyst slice (arm64) to SunderstoneRustFFI.xcframework, for the
# block editor's app. build-apple.sh runs it last; it needs nothing but the
# xcframework's macOS slice.
#
# Rust's own Catalyst target (aarch64-apple-ios-macabi) isn't needed: a
# Catalyst process is a macOS process, so the macOS objects are joined into
# one and marked as built for Catalyst.
set -eu
cd "$(dirname "$0")"
xcf=../macos/SunderstoneKit/Frameworks/SunderstoneRustFFI.xcframework
[ -d "$xcf" ] || { echo "error: no $xcf (run core/build-apple.sh)" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
lipo -thin arm64 "$xcf"/macos-*/libsunderstone_ffi.a -output "$tmp/mac.a"
ld -r -arch arm64 -platform_version macos 26.0 26.0 -all_load "$tmp/mac.a" -o "$tmp/mac.o"
vtool -set-build-version maccatalyst 26.0 26.0 -replace -output "$tmp/catalyst.o" "$tmp/mac.o"
mkdir "$tmp/catalyst"
ar rcs "$tmp/catalyst/libsunderstone_ffi.a" "$tmp/catalyst.o"

slices=
for d in "$xcf"/*/; do
  case "$d" in *maccatalyst*) continue ;; esac
  slices="$slices -library ${d}libsunderstone_ffi.a -headers ${d}Headers"
done
headers=$(ls -d "$xcf"/macos-*/Headers)
# shellcheck disable=SC2086
xcodebuild -create-xcframework $slices \
  -library "$tmp/catalyst/libsunderstone_ffi.a" -headers "$headers" \
  -output "$tmp/SunderstoneRustFFI.xcframework" > /dev/null
rm -rf "$xcf"
mv "$tmp/SunderstoneRustFFI.xcframework" "$xcf"

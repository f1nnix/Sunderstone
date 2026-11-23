#!/bin/sh
# Builds the Rust core (core/konijn-ffi) for the Apple apps:
#   core/build-apple.sh                      debug
#   core/build-apple.sh --release            release
#   core/build-apple.sh --offline            either, without the network
#
# 1. the static library for each Apple target whose Rust standard library is
#    installed: macOS arm64 + x86_64 (joined with lipo; both required), and,
#    when their targets exist, iOS devices (aarch64-apple-ios) and the iOS
#    simulator (aarch64-apple-ios-sim, plus x86_64-apple-ios if present);
# 2. the Swift bindings, generated from that library by uniffi's own
#    generator (konijn-ffi/src/bin/uniffi-bindgen-swift.rs), so they always
#    match it: macos/KonijnKit/Sources/KonijnRust/KonijnRust.swift plus the
#    C header and module map of KonijnRustFFI;
# 3. macos/KonijnKit/Frameworks/KonijnRustFFI.xcframework, the binary target
#    Package.swift links, with a slice per platform built;
# 4. `konijn` (core/konijn-cli: the command line, and `konijn mcp`, the MCP
#    server agents reach the app through), universal (arm64 + x86_64),
#    ad-hoc signed with the hardened runtime and the identifier
#    app.konijn.cli: macos/build/Helpers/konijn, which the Konijn target
#    copies to Konijn.app/Contents/Helpers/konijn and signs again (its
#    "Embed Helpers" phase, Code Sign On Copy).
#
# The outputs are generated (and gitignored): run this before `swift build`,
# `swift test` or xcodebuild. macos/script/*.sh call it first.
set -eu
cd "$(dirname "$0")"

profile=debug
release_flag=
offline_flag=
for arg in "$@"; do
  case "$arg" in
    --release) profile=release; release_flag=--release ;;
    --offline) offline_flag=--offline ;;
    *) echo "unknown option: $arg (use --release, --offline)" >&2; exit 2 ;;
  esac
done

# The apps' minimum: objects built for an older system would make the
# linker warn about every one of them.
export MACOSX_DEPLOYMENT_TARGET=26.0
export IPHONEOS_DEPLOYMENT_TARGET=26.0

# Cross targets need a rustup toolchain: a rust from a package manager
# (which may come first on PATH, as Homebrew's does) has only its host's
# standard library. Not `rustup run`: some rustup builds leave PATH alone.
if command -v rustup > /dev/null; then
  toolchain=${RUSTUP_TOOLCHAIN:-stable}
  bin=$(dirname "$(rustup which --toolchain "$toolchain" cargo)")
  PATH="$bin:$PATH"
  export PATH
fi
sysroot=$(rustc --print sysroot)
# Never installs anything: a target is built when its standard library is here.
have() { [ -d "$sysroot/lib/rustlib/$1/lib" ]; }

mac="aarch64-apple-darwin x86_64-apple-darwin"
for t in $mac; do
  have "$t" || { echo "error: the Rust target $t is not installed (rustup target add $t)" >&2; exit 1; }
done
ios=
have aarch64-apple-ios && ios=aarch64-apple-ios
sim=
have aarch64-apple-ios-sim && sim=aarch64-apple-ios-sim
have x86_64-apple-ios && sim="$sim x86_64-apple-ios"
sim=$(echo $sim)

targets="$mac $ios $sim"
target_flags=
for t in $targets; do target_flags="$target_flags --target $t"; done
# shellcheck disable=SC2086  # the flags are words
cargo build $offline_flag -p konijn-ffi --lib $release_flag $target_flags

out=target/apple/$profile
rm -rf "$out"
mkdir -p "$out/macos" "$out/include"
lib() { echo "target/$1/$profile/libkonijn_ffi.a"; }

lipo -create -output "$out/macos/libkonijn_ffi.a" $(for t in $mac; do lib "$t"; done)
slices="-library $out/macos/libkonijn_ffi.a -headers $out/include"
if [ -n "$ios" ]; then
  mkdir -p "$out/ios"
  cp "$(lib "$ios")" "$out/ios/libkonijn_ffi.a"
  slices="$slices -library $out/ios/libkonijn_ffi.a -headers $out/include"
fi
if [ -n "$sim" ]; then
  mkdir -p "$out/ios-sim"
  # shellcheck disable=SC2046
  lipo -create -output "$out/ios-sim/libkonijn_ffi.a" $(for t in $sim; do lib "$t"; done)
  slices="$slices -library $out/ios-sim/libkonijn_ffi.a -headers $out/include"
fi

# Bindings from the library's own objects: uniffi reads the interface out of
# the konijn_ffi members, and handing it only those (not the whole archive
# with every dependency) takes seconds instead of minutes.
meta="$out/meta"
mkdir -p "$meta"
arm="$PWD/$(lib aarch64-apple-darwin)"
cp "$arm" "$meta/full.a"
(
  cd "$meta"
  ar t full.a | grep '^konijn_ffi-' | xargs ar x full.a
  ar rcs libkonijn_ffi_meta.a konijn_ffi-*.o
)
bindings="$out/bindings"
# A plain (not "framework") module map: the xcframework holds a library.
cargo run -q $offline_flag -p konijn-ffi --target aarch64-apple-darwin --features cli --bin uniffi-bindgen-swift -- \
  "$meta/libkonijn_ffi_meta.a" "$bindings" \
  --swift-sources --headers --modulemap \
  --module-name KonijnRustFFI --modulemap-filename module.modulemap
rm -rf "$meta"
cp "$bindings/KonijnRustFFI.h" "$bindings/module.modulemap" "$out/include/"

kit=../macos/KonijnKit
xcf="$kit/Frameworks/KonijnRustFFI.xcframework"
rm -rf "$xcf"
mkdir -p "$kit/Frameworks"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $slices -output "$xcf" > /dev/null

# Rewritten only when it changed, so Swift doesn't recompile for nothing.
swift_out="$kit/Sources/KonijnRust/KonijnRust.swift"
mkdir -p "$(dirname "$swift_out")"
cmp -s "$bindings/KonijnRust.swift" "$swift_out" || cp "$bindings/KonijnRust.swift" "$swift_out"

# The helper agents start (`konijn mcp`), for the app's bundle.
# shellcheck disable=SC2086
cargo build $offline_flag -p konijn-cli --bin konijn $release_flag $(for t in $mac; do echo --target "$t"; done)
helpers=../macos/build/Helpers
mkdir -p "$helpers"
# shellcheck disable=SC2046
lipo -create -output "$helpers/konijn.tmp" $(for t in $mac; do echo "target/$t/$profile/konijn"; done)
codesign --force --sign - --options runtime --identifier app.konijn.cli "$helpers/konijn.tmp"
mv -f "$helpers/konijn.tmp" "$helpers/konijn"

built="macOS"
[ -n "$ios" ] && built="$built, iOS"
[ -n "$sim" ] && built="$built, iOS Simulator"
echo "macos/KonijnKit/Frameworks/KonijnRustFFI.xcframework ($profile: $built)"
echo "macos/build/Helpers/konijn ($profile: macOS arm64 + x86_64)"
if [ -z "$ios" ] || [ -z "$sim" ]; then
  echo "note: no iOS slices (the iOS app won't link); to build them: rustup target add aarch64-apple-ios aarch64-apple-ios-sim"
fi

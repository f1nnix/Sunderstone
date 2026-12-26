#!/bin/sh
# Builds the Rust core (core/sunderstone-ffi) for the Apple apps:
#   core/build-apple.sh                      debug
#   core/build-apple.sh --release            release
#   core/build-apple.sh --offline            either, without the network
#
# 1. the static library for each Apple target whose Rust standard library is
#    installed: macOS arm64 + x86_64 (joined with lipo; both required), and,
#    when their targets exist, iOS devices (aarch64-apple-ios) and the iOS
#    simulator (aarch64-apple-ios-sim, plus x86_64-apple-ios if present);
# 2. the Swift bindings, generated from that library by uniffi's own
#    generator (sunderstone-ffi/src/bin/uniffi-bindgen-swift.rs), so they always
#    match it: macos/SunderstoneKit/Sources/SunderstoneRust/SunderstoneRust.swift plus the
#    C header and module map of SunderstoneRustFFI;
# 3. macos/SunderstoneKit/Frameworks/SunderstoneRustFFI.xcframework, the binary target
#    Package.swift links, with a slice per platform built and one for Mac Catalyst
#    (catalyst-slice.sh).
#
# The outputs are generated (and gitignored): run this before `swift build`,
# `swift test` or xcodebuild.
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
cargo build $offline_flag -p sunderstone-ffi --lib $release_flag $target_flags

out=target/apple/$profile
rm -rf "$out"
mkdir -p "$out/macos" "$out/include"
lib() { echo "target/$1/$profile/libsunderstone_ffi.a"; }

lipo -create -output "$out/macos/libsunderstone_ffi.a" $(for t in $mac; do lib "$t"; done)
slices="-library $out/macos/libsunderstone_ffi.a -headers $out/include"
if [ -n "$ios" ]; then
  mkdir -p "$out/ios"
  cp "$(lib "$ios")" "$out/ios/libsunderstone_ffi.a"
  slices="$slices -library $out/ios/libsunderstone_ffi.a -headers $out/include"
fi
if [ -n "$sim" ]; then
  mkdir -p "$out/ios-sim"
  # shellcheck disable=SC2046
  lipo -create -output "$out/ios-sim/libsunderstone_ffi.a" $(for t in $sim; do lib "$t"; done)
  slices="$slices -library $out/ios-sim/libsunderstone_ffi.a -headers $out/include"
fi

# Bindings from the library's own objects: uniffi reads the interface out of
# the sunderstone_ffi members, and handing it only those (not the whole archive
# with every dependency) takes seconds instead of minutes.
meta="$out/meta"
mkdir -p "$meta"
arm="$PWD/$(lib aarch64-apple-darwin)"
cp "$arm" "$meta/full.a"
(
  cd "$meta"
  ar t full.a | grep '^sunderstone_ffi-' | xargs ar x full.a
  ar rcs libsunderstone_ffi_meta.a sunderstone_ffi-*.o
)
bindings="$out/bindings"
# A plain (not "framework") module map: the xcframework holds a library.
cargo run -q $offline_flag -p sunderstone-ffi --target aarch64-apple-darwin --features cli --bin uniffi-bindgen-swift -- \
  "$meta/libsunderstone_ffi_meta.a" "$bindings" \
  --swift-sources --headers --modulemap \
  --module-name SunderstoneRustFFI --modulemap-filename module.modulemap
rm -rf "$meta"
cp "$bindings/SunderstoneRustFFI.h" "$bindings/module.modulemap" "$out/include/"

kit=../macos/SunderstoneKit
xcf="$kit/Frameworks/SunderstoneRustFFI.xcframework"
rm -rf "$xcf"
mkdir -p "$kit/Frameworks"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $slices -output "$xcf" > /dev/null
# The block editor runs on the Mac through Catalyst.
./catalyst-slice.sh

# Rewritten only when it changed, so Swift doesn't recompile for nothing.
swift_out="$kit/Sources/SunderstoneRust/SunderstoneRust.swift"
mkdir -p "$(dirname "$swift_out")"
cmp -s "$bindings/SunderstoneRust.swift" "$swift_out" || cp "$bindings/SunderstoneRust.swift" "$swift_out"

built="macOS, Mac Catalyst"
[ -n "$ios" ] && built="$built, iOS"
[ -n "$sim" ] && built="$built, iOS Simulator"
echo "macos/SunderstoneKit/Frameworks/SunderstoneRustFFI.xcframework ($profile: $built)"
if [ -z "$ios" ] || [ -z "$sim" ]; then
  echo "note: no iOS slices (the iOS app won't link); to build them: rustup target add aarch64-apple-ios aarch64-apple-ios-sim"
fi

#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 BUILD_DIRECTORY" >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
out=$(cd "$1" && pwd)
revision=1d50055985c521dde0d784f042b8fbc5fcd6958e
fix="$here/metal-language-version.patch"
patch_hash=$(shasum -a 256 < "$fix" | cut -c1-64)
source="$out/llama-$revision-${patch_hash:0:12}"
if [[ ! -f "$source/include/llama.h" ]]; then
    archive=$(mktemp "${TMPDIR:-/tmp}/azk-llama.XXXXXXXX")
    trap 'rm -f "$archive"' EXIT
    curl -fsSL --retry 2 "https://codeload.github.com/azooKey/llama.cpp/tar.gz/$revision" -o "$archive"
    mkdir -p "$source"
    tar xzf "$archive" --strip-components=1 -C "$source"
fi

# Keep BF16 kernels available to both Xcode and SwiftPM-built host programs.
if ! patch -s -F 0 -d "$source" -p1 --dry-run --reverse --force < "$fix"; then
    patch -F 0 -d "$source" -p1 --forward --batch < "$fix"
fi

name=ZenzBackend
build_slice() {
    local directory=$1 system=$2 sdk=$3 minimum=$4 arch=$5
    cmake -S "$here" -B "$out/$directory" \
        -DAZK_LLAMA_SOURCE="$source" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$minimum" -DCMAKE_OSX_ARCHITECTURES="$arch"
    cmake --build "$out/$directory" --target "$name" --parallel "${AZK_BUILD_JOBS:-6}"
}

build_slice macos-arm64 Darwin macosx 13.0 arm64
build_slice macos-x86_64 Darwin macosx 13.0 x86_64
build_slice ios-arm64 iOS iphoneos 17.0 arm64
build_slice ios-sim-arm64 iOS iphonesimulator 17.0 arm64
build_slice ios-sim-x86_64 iOS iphonesimulator 17.0 x86_64
build_slice tvos-arm64 tvOS appletvos 16.4 arm64
build_slice tvos-sim-arm64 tvOS appletvsimulator 16.4 arm64
build_slice tvos-sim-x86_64 tvOS appletvsimulator 16.4 x86_64
build_slice xros-arm64 visionOS xros 1.0 arm64
build_slice xros-sim-arm64 visionOS xrsimulator 1.0 arm64
build_slice xros-sim-x86_64 visionOS xrsimulator 1.0 x86_64

stage=$(mktemp -d "${TMPDIR:-/tmp}/azk-framework.XXXXXXXX")
trap 'rm -rf "$stage"; if [[ -n "${archive:-}" ]]; then rm -f "$archive"; fi' EXIT

stage_framework() {
    local platform=$1 primary=$2 secondary=${3:-}
    local framework="$stage/$platform/$name.framework"
    mkdir -p "$stage/$platform"
    ditto "$out/$primary/$name.framework" "$framework"
    local content="$framework"
    local resources="$framework"
    if [[ "$platform" == macos ]]; then
        content="$framework/Versions/A"
        resources="$content/Resources"
        ln -s Versions/Current/Headers "$framework/Headers"
        ln -s Versions/Current/Modules "$framework/Modules"
    fi
    if [[ -n "$secondary" ]]; then
        xcrun lipo -create "$out/$primary/$name.framework/$name" \
            "$out/$secondary/$name.framework/$name" -output "$content/$name"
    fi
    mkdir -p "$content/Headers" "$content/Modules"
    install -m 644 "$here/../../Sources/CZenzBackend/include/AZKNeuralBackend.h" "$content/Headers/AZKNeuralBackend.h"
    install -m 644 "$here/module.modulemap" "$content/Modules/module.modulemap"
    install -m 644 "$here/LLAMA-LICENSE" "$resources/LLAMA-LICENSE"
    codesign --force --sign "${AZK_SIGN_IDENTITY:--}" "$framework"
}

stage_framework macos macos-arm64 macos-x86_64
stage_framework ios ios-arm64
stage_framework ios-simulator ios-sim-arm64 ios-sim-x86_64
stage_framework tvos tvos-arm64
stage_framework tvos-simulator tvos-sim-arm64 tvos-sim-x86_64
stage_framework xros xros-arm64
stage_framework xros-simulator xros-sim-arm64 xros-sim-x86_64

xcodebuild -create-xcframework \
    -framework "$stage/macos/$name.framework" \
    -framework "$stage/ios/$name.framework" \
    -framework "$stage/ios-simulator/$name.framework" \
    -framework "$stage/tvos/$name.framework" \
    -framework "$stage/tvos-simulator/$name.framework" \
    -framework "$stage/xros/$name.framework" \
    -framework "$stage/xros-simulator/$name.framework" \
    -output "$stage/$name.xcframework"
codesign --force --sign "${AZK_SIGN_IDENTITY:--}" "$stage/$name.xcframework"
rm -rf "$out/$name.xcframework"
ditto "$stage/$name.xcframework" "$out/$name.xcframework"
# SwiftPM extracts with unzip, which does not restore macOS AppleDouble metadata.
ditto -c -k --norsrc --noextattr --noacl --keepParent "$out/$name.xcframework" "$out/$name.xcframework.zip"
swift package compute-checksum "$out/$name.xcframework.zip"

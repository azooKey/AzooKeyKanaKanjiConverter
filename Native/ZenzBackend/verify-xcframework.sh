#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 ZenzBackend.xcframework.zip" >&2
    exit 2
fi

staging=$(mktemp -d "${TMPDIR:-/tmp}/azk-verify.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
/usr/bin/unzip -q "$1" -d "$staging"
bundle="$staging/ZenzBackend.xcframework"
codesign --verify --strict --all-architectures -R='anchor apple generic' "$bundle"

verify_slice() {
    local slice=$1
    shift
    local framework="$bundle/$slice/ZenzBackend.framework"
    local binary="$framework/ZenzBackend"
    codesign --verify --strict --all-architectures -R='anchor apple generic' "$framework"
    for arch in "$@"; do
        xcrun lipo "$binary" -verify_arch "$arch"
        test "$(xcrun nm -gjU -arch "$arch" "$binary")" = '_azk_neural_backend_v1'
    done
}

verify_slice macos-arm64_x86_64 arm64 x86_64
verify_slice ios-arm64 arm64
verify_slice ios-arm64_x86_64-simulator arm64 x86_64
verify_slice tvos-arm64 arm64
verify_slice tvos-arm64_x86_64-simulator arm64 x86_64
verify_slice xros-arm64 arm64
verify_slice xros-arm64_x86_64-simulator arm64 x86_64

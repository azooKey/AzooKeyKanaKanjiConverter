#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 BUILD_DIRECTORY" >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
out=$(cd "$1" && pwd)
revision=66afb885a8ddcc0511798aec9fb5a01017941018
source="$out/llama-$revision"
if [[ ! -f "$source/include/llama.h" ]]; then
    stage=$(mktemp -d "$out/llama-download.XXXXXXXX")
    trap 'rm -rf "$stage"' EXIT
    mkdir "$stage/source"
    curl -fsSL --retry 2 "https://codeload.github.com/azooKey/llama.cpp/tar.gz/$revision" -o "$stage/source.tgz"
    tar xzf "$stage/source.tgz" --strip-components=1 -C "$stage/source"
    mv "$stage/source" "$source"
fi

cmake -S "$here" -B "$out/build" -DAZK_LLAMA_SOURCE="$source" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build "$out/build" --target azk-nagamochi --parallel "${AZK_BUILD_JOBS:-6}"
install -m 755 "$out/build/libazk-nagamochi.dylib" "$out/libazk-nagamochi.dylib"
install -m 644 "$source/LICENSE" "$out/LLAMA-LICENSE"

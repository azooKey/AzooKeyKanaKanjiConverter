#!/bin/bash
set -e

USE_ZENZAI=0
USE_ZENZAI_CPU=0
USE_DEBUG=0

# 引数の解析
for arg in "$@"; do
  if [ "$arg" = "--zenzai" ]; then
    USE_ZENZAI=1
  fi
  if [ "$arg" = "--zenzai-cpu" ]; then
    USE_ZENZAI_CPU=1
  fi
  if [ "$arg" = "--debug" ]; then
    echo "⚠️ Debug mode is enabled. This may cause performance issues."
    USE_DEBUG=1
  fi
done

if [ "$USE_DEBUG" -eq 1 ]; then
  CONFIGURATION="debug"
else
  CONFIGURATION="release"
fi

if [ "$USE_ZENZAI" -eq 1 ]; then
  echo "📦 Building with Zenzai support..."
  swift build -c $CONFIGURATION -Xcxx -xobjective-c++ --traits Zenzai
elif [ "$USE_ZENZAI_CPU" -eq 1 ]; then
  echo "📦 Building with ZenzaiCPU (CPU-only) support..."
  swift build -c $CONFIGURATION -Xcxx -xobjective-c++ --traits ZenzaiCPU
else
  echo "📦 Building..."
  swift build -c $CONFIGURATION -Xcxx -xobjective-c++
fi

# Install the native framework selected by SwiftPM when building with Zenzai.
RPATH="/usr/local/lib/"
BINARY_PATH=".build/${CONFIGURATION}/CliTool"
linked_libraries=$(otool -L "$BINARY_PATH")
ADDED_RPATH=0
for framework in llama ZenzBackend; do
  if grep -Fq "@rpath/$framework.framework/" <<< "$linked_libraries"; then
    sudo cp -R ".build/${CONFIGURATION}/$framework.framework" "$RPATH"
    if ! otool -l "$BINARY_PATH" | grep -Fq "$RPATH"; then
      install_name_tool -add_rpath "$RPATH" "$BINARY_PATH"
      ADDED_RPATH=1
    fi
  fi
done

# Editing Mach-O load commands invalidates the existing signature.
if [ "$USE_DEBUG" -eq 1 ] || [ "$ADDED_RPATH" -eq 1 ]; then
  codesign --force --sign - "$BINARY_PATH"
fi

# Install
sudo cp -f .build/${CONFIGURATION}/CliTool /usr/local/bin/anco

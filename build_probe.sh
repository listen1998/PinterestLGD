#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUTPUT="$ROOT_DIR/PGBProbe.dylib"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"

xcrun --sdk iphoneos clang \
  -dynamiclib \
  -arch arm64 \
  -isysroot "$SDK_PATH" \
  -miphoneos-version-min=15.0 \
  -fobjc-arc \
  -framework Foundation \
  -framework CoreGraphics \
  -framework UIKit \
  -install_name @rpath/PGBProbe.dylib \
  "$ROOT_DIR/PGBProbe.m" \
  -o "$OUTPUT"

echo "Built $OUTPUT"

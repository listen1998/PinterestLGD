#!/bin/sh
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -dynamiclib -arch arm64 -isysroot "$SDK_PATH" \
  -miphoneos-version-min=15.0 -fobjc-arc -framework Foundation -framework UIKit -framework QuartzCore \
  -framework CoreGraphics -install_name @rpath/PGBTabBar.dylib \
  "$ROOT_DIR/PGBTabBar.m" -o "$ROOT_DIR/PGBTabBar.dylib"
echo "Built $ROOT_DIR/PGBTabBar.dylib"

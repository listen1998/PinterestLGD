#!/bin/sh
# Build the Pinterest Glass Bar dylibs.
#
#   ./build.sh          build both PGBTabBar.dylib and PGBProbe.dylib
#   ./build.sh tabbar   build only PGBTabBar.dylib (the tweak)
#   ./build.sh probe    build only PGBProbe.dylib (tools/PGBProbe.m)
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"

build_dylib() {
    name="$1"
    source="$2"
    output="$ROOT_DIR/$name.dylib"
    xcrun --sdk iphoneos clang \
        -dynamiclib \
        -arch arm64 \
        -isysroot "$SDK_PATH" \
        -miphoneos-version-min=15.0 \
        -fobjc-arc \
        -framework Foundation \
        -framework CoreGraphics \
        -framework UIKit \
        -framework QuartzCore \
        -install_name "@rpath/$name.dylib" \
        "$ROOT_DIR/$source" \
        -o "$output"
    echo "Built $output"
}

case "${1:-all}" in
    all)
        build_dylib PGBTabBar PGBTabBar.m
        build_dylib PGBProbe tools/PGBProbe.m
        ;;
    tabbar)
        build_dylib PGBTabBar PGBTabBar.m
        ;;
    probe)
        build_dylib PGBProbe tools/PGBProbe.m
        ;;
    *)
        echo "usage: $0 [all|tabbar|probe]" >&2
        exit 1
        ;;
esac

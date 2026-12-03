#!/usr/bin/env bash
# libmedia_ext.m -> libmedia_ext.dylib
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SRC:-$SCRIPT_DIR/libmedia_ext.m}"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/build}"
NAME="${DYLIB_NAME:-libmedia_ext}"
MIN_IOS="${MIN_IOS:-14.0}"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$OUT_DIR"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -mios-version-min="$MIN_IOS" \
  -isysroot "$SDK" \
  -fno-objc-arc -fblocks -O2 -dynamiclib \
  -install_name "@executable_path/${NAME}.dylib" \
  -framework Foundation \
  "$SRC" -o "$OUT_DIR/${NAME}.dylib"

strip -x "$OUT_DIR/${NAME}.dylib"
xcrun lipo -info "$OUT_DIR/${NAME}.dylib"

#!/usr/bin/env bash
# VersionSpoof.m -> libmedia_ext.dylib
# 在 macOS + Xcode 环境下运行（Codemagic 的 mac_mini_m2 实例自带）
set -euo pipefail

SRC="${SRC:-VersionSpoof.m}"
OUT_DIR="${OUT_DIR:-build}"
NAME="${DYLIB_NAME:-libmedia_ext}"
MIN_IOS="${MIN_IOS:-14.0}"
POPUP_BLOCK="${POPUP_BLOCK:-0}"
SPOOF_MODE="${SPOOF_MODE:-1}"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK      = $SDK"
echo "MIN_IOS  = $MIN_IOS"
echo "SRC      = $SRC"

mkdir -p "$OUT_DIR"

build_arch() {
  local arch="$1"
  local out="$OUT_DIR/${NAME}-${arch}.dylib"
  clang \
    -arch "$arch" \
    -dynamiclib \
    -fobjc-arc \
    -O2 \
    -Wno-deprecated-declarations \
    -isysroot "$SDK" \
    -mios-version-min="$MIN_IOS" \
    -DVS_ENABLE_POPUP_BLOCK="$POPUP_BLOCK" \
    -DVS_SPOOF_MODE="$SPOOF_MODE" \
    -framework Foundation \
    -framework UIKit \
    -Wl,-undefined,dynamic_lookup \
    -install_name "@executable_path/${NAME}.dylib" \
    -o "$out" \
    "$SRC"
  echo "  -> $out"
}

SLICES=()

echo "[1/3] arm64"
build_arch arm64
SLICES+=("$OUT_DIR/${NAME}-arm64.dylib")

echo "[2/3] arm64e"
if build_arch arm64e 2>/dev/null; then
  SLICES+=("$OUT_DIR/${NAME}-arm64e.dylib")
else
  echo "  arm64e 编译失败（当前 clang 不支持该 arch），仅产出 arm64"
fi

echo "[3/3] lipo 合并"
if [ "${#SLICES[@]}" -gt 1 ]; then
  xcrun lipo -create "${SLICES[@]}" -output "$OUT_DIR/${NAME}.dylib"
else
  cp "${SLICES[0]}" "$OUT_DIR/${NAME}.dylib"
fi
rm -f "$OUT_DIR/${NAME}-arm64.dylib" "$OUT_DIR/${NAME}-arm64e.dylib"

lipo -info "$OUT_DIR/${NAME}.dylib"
echo "OK: $OUT_DIR/${NAME}.dylib"

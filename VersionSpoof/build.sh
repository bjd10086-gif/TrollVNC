#!/usr/bin/env bash
# VersionSpoof.m -> libmedia_ext.dylib
# 在 macOS + Xcode 环境下运行（Codemagic / GitHub macos runner 自带）
set -euo pipefail

SRC="${SRC:-VersionSpoof.m}"
OUT_DIR="${OUT_DIR:-build}"
NAME="${DYLIB_NAME:-libmedia_ext}"
MIN_IOS="${MIN_IOS:-14.0}"
POPUP_BLOCK="${POPUP_BLOCK:-0}"
SPOOF_MODE="${SPOOF_MODE:-1}"
# 默认只编 arm64（够用且最快）；需要双架构就 ARCHS="arm64 arm64e"
ARCHS="${ARCHS:-arm64}"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK        = $SDK"
echo "MIN_IOS    = $MIN_IOS"
echo "SRC        = $SRC"
echo "ARCHS      = $ARCHS"
echo "SPOOF_MODE = $SPOOF_MODE"
echo "POPUP_BLOCK= $POPUP_BLOCK"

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
for ARCH in $ARCHS; do
  echo "[build] $ARCH"
  if build_arch "$ARCH"; then
    SLICES+=("$OUT_DIR/${NAME}-${ARCH}.dylib")
  else
    echo "  $ARCH 编译失败，跳过"
  fi
done

if [ "${#SLICES[@]}" -eq 0 ]; then
  echo "没有可用产物"
  exit 1
elif [ "${#SLICES[@]}" -eq 1 ]; then
  cp "${SLICES[0]}" "$OUT_DIR/${NAME}.dylib"
else
  xcrun lipo -create "${SLICES[@]}" -output "$OUT_DIR/${NAME}.dylib"
fi

rm -f "$OUT_DIR/${NAME}-arm64.dylib" "$OUT_DIR/${NAME}-arm64e.dylib"

lipo -info "$OUT_DIR/${NAME}.dylib"
echo "OK: $OUT_DIR/${NAME}.dylib"

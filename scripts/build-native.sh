#!/usr/bin/env bash
# Builds the libcimbar static libraries + cfc_bridge for iOS (arm64, device)
# and merges them into a single libcfc_all.a used by the Xcode project.
#
# Usage: scripts/build-native.sh <path-to-opencv2.framework>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENCV_FRAMEWORK="${1:-$ROOT/opencv/opencv2.framework}"
BUILD="$ROOT/build-ios"

if [ ! -d "$OPENCV_FRAMEWORK/Headers" ]; then
  echo "opencv2.framework not found at $OPENCV_FRAMEWORK" >&2
  exit 1
fi

# The framework stores its headers flat (core.hpp, opencv.hpp, ...); libcimbar
# includes them as <opencv2/...>, so expose them through an opencv2 symlink.
INC_DIR="$ROOT/opencv_headers"
rm -rf "$INC_DIR"
mkdir -p "$INC_DIR"
ln -s "$OPENCV_FRAMEWORK/Headers" "$INC_DIR/opencv2"

rm -rf "$BUILD"
cmake -S "$ROOT/native" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DOPENCV_HEADERS="$INC_DIR" \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO

cmake --build "$BUILD" --parallel "$(sysctl -n hw.ncpu)"

echo "--- built archives ---"
find "$BUILD" -name '*.a' -print

mkdir -p "$BUILD/merged"
# note: MinSizeRel build; libtool merges the per-target archives
LIBS=()
for name in cfc_bridge cimb_translator extractor correct wirehair zstd; do
  f="$(find "$BUILD" -name "lib${name}.a" | head -n1 || true)"
  if [ -z "$f" ]; then
    echo "missing lib${name}.a" >&2
    exit 1
  fi
  LIBS+=("$f")
done

echo "--- merging into libcfc_all.a ---"
libtool -static -o "$BUILD/merged/libcfc_all.a" "${LIBS[@]}"
ls -la "$BUILD/merged/libcfc_all.a"

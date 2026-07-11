#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
APP="$BUILD_DIR/DiskScope.app"
ARCH_BUILD="$BUILD_DIR/arch"

if [[ ! -f "$ROOT/Resources/AppIcon.icns" || "$ROOT/Resources/AppIcon.svg" -nt "$ROOT/Resources/AppIcon.icns" ]]; then
  "$ROOT/make-icon.sh"
fi

rm -rf "$BUILD_DIR"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ARCH_BUILD"

for ARCH in arm64 x86_64; do
  xcrun clang \
    -O3 \
    -target "$ARCH-apple-macos14.0" \
    -c "$ROOT/Sources/DiskScanner.c" \
    -o "$ARCH_BUILD/DiskScanner-$ARCH.o"

  xcrun swiftc \
    -parse-as-library \
    -O \
    -whole-module-optimization \
    -target "$ARCH-apple-macos14.0" \
    "$ROOT/Sources/DiskScopeApp.swift" \
    "$ROOT/Sources/FastDiskScanner.swift" \
    "$ARCH_BUILD/DiskScanner-$ARCH.o" \
    -import-objc-header "$ROOT/Sources/DiskScanner.h" \
    -o "$ARCH_BUILD/DiskScope-$ARCH" \
    -framework SwiftUI \
    -framework AppKit \
    -framework Combine
done

lipo -create \
  "$ARCH_BUILD/DiskScope-arm64" \
  "$ARCH_BUILD/DiskScope-x86_64" \
  -output "$APP/Contents/MacOS/DiskScope"

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
codesign --force --deep --sign - "$APP"

echo "$APP"

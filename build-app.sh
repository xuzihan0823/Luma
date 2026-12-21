#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/ClipForge.app"
BUILD_PATH="${BUILD_PATH:-$ROOT/.build}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

swift build -c release --package-path "$ROOT" --build-path "$BUILD_PATH"
PRODUCTS="$(swift build -c release --package-path "$ROOT" --build-path "$BUILD_PATH" --show-bin-path)"
[[ -x "$PRODUCTS/ClipForge" ]] || { print -u2 "Missing release executable at $PRODUCTS/ClipForge"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/ClipForge" "$APP/Contents/MacOS/ClipForge"
cp "$ROOT/Packaging/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$APP/Contents/MacOS/ClipForge"

codesign --force --deep --sign "$CODESIGN_IDENTITY" --identifier com.clipforge.screenshot "$APP"
plutil -lint "$APP/Contents/Info.plist"
codesign --verify --deep --strict "$APP"
print "Built $APP"

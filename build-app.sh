#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/Luma.app"
BUILD_PATH="${BUILD_PATH:-$ROOT/.build}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

# AppKit uses the linked SDK to choose its control appearance. Swift Build can
# otherwise record the deployment target for both versions.
MIN_OS="$(plutil -extract LSMinimumSystemVersion raw -o - "$ROOT/Packaging/Info.plist")"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
"$ROOT/build-stitch.sh"
swift build -c release --package-path "$ROOT" --build-path "$BUILD_PATH" \
  -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_OS" -Xlinker "$SDK_VERSION"
PRODUCTS="$(swift build -c release --package-path "$ROOT" --build-path "$BUILD_PATH" --show-bin-path)"
[[ -x "$PRODUCTS/Luma" ]] || { print -u2 "Missing release executable at $PRODUCTS/Luma"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/Luma" "$APP/Contents/MacOS/Luma"
cp "$ROOT/Packaging/Info.plist" "$APP/Contents/Info.plist"
if [[ -f "$ROOT/Packaging/AppIcon.icns" ]]; then
  cp "$ROOT/Packaging/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
cp -R "$ROOT"/Sources/LumaCore/Localization/*.lproj "$APP/Contents/Resources/"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/Luma-LICENSE.txt"
cp "$ROOT/Rust/vendor/LICENSE-MIT" "$APP/Contents/Resources/Mark-Shot-LICENSE-MIT.txt"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$APP/Contents/MacOS/Luma"

codesign --force --deep --sign "$CODESIGN_IDENTITY" --identifier com.clipforge.screenshot "$APP"
plutil -lint "$APP/Contents/Info.plist"
codesign --verify --deep --strict "$APP"
print "Built $APP"

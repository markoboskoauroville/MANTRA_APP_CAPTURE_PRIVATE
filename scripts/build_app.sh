#!/usr/bin/env bash
# Builds "Mantra App Capture.app" (universal arm64 + x86_64) into ./dist
#
#   ./scripts/build_app.sh                         # ad-hoc signed, fine for your own Mac
#   CODESIGN_IDENTITY="Developer ID Application: …" ./scripts/build_app.sh   # hardened + signed
set -euo pipefail
cd "$(dirname "$0")/.."

APP="dist/Mantra App Capture.app"
ARCHS=(--arch arm64 --arch x86_64)

swift build -c release "${ARCHS[@]}"
BIN_DIR="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MantraAppCapture" "$APP/Contents/MacOS/MantraAppCapture"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# App icon: Resources/AppIcon.iconset (made by scripts/make_icon.py) -> AppIcon.icns
iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${CODESIGN_IDENTITY:--}"
if [ "$IDENTITY" = "-" ]; then
  codesign --force --deep --sign - "$APP"
else
  codesign --force --deep --options runtime \
    --entitlements Resources/MantraAppCapture.entitlements --sign "$IDENTITY" "$APP"
fi

echo "Built: $APP"
echo "Open it with:  open \"$APP\""

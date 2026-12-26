#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Greencord"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/dist/${APP_NAME}.app/Contents/Info.plist" 2>/dev/null || echo "0.2.0")"
ARCH="$(uname -m)"
DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
DIST_DIR="$ROOT_DIR/dist"
STAGE_DIR="$ROOT_DIR/build/dmg-stage"
DMG_PATH="$DIST_DIR/$DMG_NAME"

if [ "${SKIP_APP_BUILD:-0}" != "1" ]; then
    "$ROOT_DIR/scripts/build-app.sh"
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DIST_DIR/${APP_NAME}.app/Contents/Info.plist")"
DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"

echo "==> Staging ${DMG_NAME}..."
rm -rf "$STAGE_DIR" "$DMG_PATH"
mkdir -p "$STAGE_DIR"
cp -R "$DIST_DIR/${APP_NAME}.app" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating compressed DMG with hdiutil..."
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

rm -rf "$STAGE_DIR"
echo "==> Done! DMG installer: $DMG_PATH ($(du -h "$DMG_PATH" | awk '{print $1}'))"

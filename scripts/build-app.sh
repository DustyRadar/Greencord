#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Greencord"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"

echo "==> Step 1: Build Rust MTP core static library"
"$ROOT_DIR/scripts/build-core.sh"

echo "==> Step 2: Build SwiftPM release binaries (Greencord + greencord-watcher)"
cd "$ROOT_DIR/app"
if ! xcode-select -p >/dev/null 2>&1 && [ -d /Library/Developer/CommandLineTools ]; then
    export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
# Use MacOSX26.sdk when full Xcode isn't installed (MacOSX27.sdk requires Xcode's SwiftUIMacros plugin).
if [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk ] && [ ! -d /Applications/Xcode.app ]; then
    export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
fi
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/greencord-clang-cache-26}"
swift build -c release --build-system native --disable-sandbox --cache-path /tmp/greencord-swiftpm-cache

BIN_DIR="$(swift build -c release --build-system native --disable-sandbox --cache-path /tmp/greencord-swiftpm-cache --show-bin-path)"

echo "==> Step 3: Assemble ${APP_NAME}.app bundle"
rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$BIN_DIR/Greencord" "$CONTENTS/MacOS/Greencord"
cp "$BIN_DIR/greencord-watcher" "$CONTENTS/MacOS/greencord-watcher"
chmod +x "$CONTENTS/MacOS/Greencord" "$CONTENTS/MacOS/greencord-watcher"

# Generate app icon (direct ICNS output)
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" \
    SDKROOT="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk}" \
    CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/greencord-clang-cache-26}" \
    swift "$ROOT_DIR/scripts/make-icon.swift" "$CONTENTS/Resources/AppIcon.icns"

cat > "$CONTENTS/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Greencord</string>
    <key>CFBundleDisplayName</key>
    <string>Greencord</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.greencord.app</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleExecutable</key>
    <string>Greencord</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>MIT License © 2026 Greencord Contributors</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_FC9F5ED42C8A._tcp</string>
    </array>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Greencord uses your local Wi-Fi network to discover and transfer files with nearby Android phones via Quick Share.</string>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>io.github.greencord.remote-item</string>
            <key>UTTypeDescription</key>
            <string>Greencord Remote File</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.item</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

echo "==> Step 4: Ad-hoc codesign bundle"
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done! App bundle: $APP_BUNDLE ($(du -sh "$APP_BUNDLE" | awk '{print $1}'))"

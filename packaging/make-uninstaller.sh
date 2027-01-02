#!/bin/bash
# Build "Uninstall ClipKeep.app" — a small signed app with native dialogs,
# replacing the old Uninstall ClipKeep.command shell script (which opened
# Terminal and hit Gatekeeper script friction). macOS only.
# Usage: bash packaging/make-uninstaller.sh [version] [output-dir]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-2.28.1}"
OUT_DIR="${2:-.}"
APP="$OUT_DIR/Uninstall ClipKeep.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -o "$APP/Contents/MacOS/UninstallClipKeep" \
    packaging/uninstaller/main.swift -framework Cocoa

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Uninstall ClipKeep</string>
    <key>CFBundleDisplayName</key>
    <string>Uninstall ClipKeep</string>
    <key>CFBundleIdentifier</key>
    <string>io.starterdev.clipkeep.uninstaller</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>UninstallClipKeep</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>11.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

# Ad-hoc signature, same as the main app. Fail loud: a silently unsigned
# uninstaller must never ship.
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "Built $APP (ad-hoc signed, signature verified)"

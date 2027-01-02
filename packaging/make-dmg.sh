#!/bin/bash
# Build the designed ClipKeep DMG (Lagoon Light) from an already-built
# ClipKeep.app in the repo root. macOS only (hdiutil + Finder layout).
# Usage: bash packaging/make-dmg.sh [version]   e.g. bash packaging/make-dmg.sh 2.28.1
# Produces: ClipKeep-<version>.dmg  (zip asset for the in-app updater is separate)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' ClipKeep.app/Contents/Info.plist)}"
DMG="ClipKeep-${VERSION}.dmg"
VOLNAME="ClipKeep ${VERSION}"
STAGE="$(mktemp -d)/dmg-stage"
RW_DMG="$(mktemp -d)/rw.dmg"
mkdir -p "$STAGE/.background"

echo "Packaging $DMG (volume: $VOLNAME)"
cp -R ClipKeep.app "$STAGE/ClipKeep.app"
ln -s /Applications "$STAGE/Applications"
# Signed uninstaller app (native dialogs; no Terminal/.command friction).
bash packaging/make-uninstaller.sh "$VERSION" "$STAGE"
swift packaging/make-background.swift "$STAGE/.background/background.png" "v${VERSION}"
if [ -f AppIcon.icns ]; then
  cp AppIcon.icns "$STAGE/.VolumeIcon.icns"
fi

# Read-write image first so Finder layout can be written into it.
hdiutil create -volname "$VOLNAME" -srcfolder "$STAGE" -ov -format UDRW -fs HFS+ "$RW_DMG" >/dev/null
MOUNT_DIR="$(hdiutil attach "$RW_DMG" -nobrowse | awk -F'\t' '/\/Volumes\// {print $NF}' | tail -1)"
echo "Mounted at $MOUNT_DIR"
# Volume icon flag (best effort; needs Xcode tools for SetFile).
SetFile -a C "$MOUNT_DIR" 2>/dev/null || true

# Finder window: 660x480, Lagoon Light background, drag layout.
osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOLNAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 600}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 96
    set background picture of viewOptions to file ".background:background.png"
    set position of item "ClipKeep.app" of container window to {165, 275}
    set position of item "Applications" of container window to {495, 275}
    set position of item "Uninstall ClipKeep.app" of container window to {330, 425}
    update without registering applications
    delay 2
    close
  end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$MOUNT_DIR" >/dev/null
rm -f "$DMG"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")" "$(dirname "$RW_DMG")"
echo "Built $DMG"
shasum -a 256 "$DMG"

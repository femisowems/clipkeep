#!/bin/bash
# Uninstall ClipKeep — removes the app and its preferences.
# Your clips are only deleted if you explicitly confirm below.
set -u

APP="/Applications/ClipKeep.app"
PREFS="$HOME/Library/Preferences/io.starterdev.clipkeep.plist"
DATA="$HOME/Library/Application Support/ClipKeep"
CACHES="$HOME/Library/Caches/io.starterdev.clipkeep"

echo "Uninstall ClipKeep"
echo "=================="
echo
echo "This will remove:"
echo "  - $APP"
echo "  - $PREFS (preferences)"
echo
read -r -p "Continue? [y/N] " answer
case "$answer" in
  y|Y|yes|YES) ;;
  *) echo "Cancelled — nothing was removed."; exit 0 ;;
esac

# Quit ClipKeep if it is running.
osascript -e 'tell application "ClipKeep" to quit' 2>/dev/null || true
sleep 1
pkill -x ClipKeep 2>/dev/null || true

rm -rf "$APP"
rm -f "$PREFS"
defaults delete io.starterdev.clipkeep 2>/dev/null || true
echo "Removed the app and its preferences."

if [ -d "$DATA" ]; then
  echo
  echo "Your clips are still on this Mac:"
  echo "  $DATA"
  echo "Keeping them means a future reinstall picks up right where you left off."
  echo
  read -r -p "Delete your clips too? This cannot be undone. [y/N] " clips
  case "$clips" in
    y|Y|yes|YES)
      rm -rf "$DATA" "$CACHES"
      echo "Clips deleted."
      ;;
    *)
      echo "Clips kept at $DATA"
      ;;
  esac
fi

echo
echo "Done. Thanks for trying ClipKeep — StarterDev"
read -r -p "Press Return to close."

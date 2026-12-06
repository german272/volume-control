#!/bin/bash
# Builds VolumeMixer.app into ./build. `./build.sh install` also copies it to /Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/VolumeMixer"

APP=build/VolumeMixer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VolumeMixer"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature. Permissions (Accessibility etc.) are tied to it, so after a rebuild
# macOS may ask for them again.
codesign --force --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  pkill -x VolumeMixer 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/VolumeMixer.app
  cp -R "$APP" /Applications/
  open /Applications/VolumeMixer.app
  echo "Installed to /Applications and launched"
fi

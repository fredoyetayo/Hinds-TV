#!/usr/bin/env bash
# Builds Hinds TV.app (Apple Silicon + Intel) and a .dmg into mac/dist/. Runs on macOS with Xcode.
#   mac/scripts/package.sh [version] [build]
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:-0.1.0}"
BUILD="${2:-1}"
APP="dist/Hinds TV.app"

swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/HindsTV"

rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/HindsTV"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Packaging/Info.plist > "$APP/Contents/Info.plist"

# App icon from the TV app's launcher icon.
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
SRC=../app/src/main/res/mipmap-xxxhdpi/ic_launcher.png
for size in 16 32 128 256 512; do
  sips -z $size $size "$SRC" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$SRC" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature: required for Apple Silicon. Not notarised, so the first open needs
# System Settings → Privacy & Security → Open Anyway (see mac/README.md).
codesign --force --deep --sign - "$APP"

ln -s /Applications dist/Applications
hdiutil create -volname "Hinds TV" -srcfolder dist -ov -format UDZO dist/HindsTV-mac.dmg >/dev/null
rm dist/Applications
(cd dist && ditto -c -k --keepParent "Hinds TV.app" HindsTV-mac.zip)
echo "Built $APP, dist/HindsTV-mac.dmg and dist/HindsTV-mac.zip ($VERSION, build $BUILD)"

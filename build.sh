#!/bin/bash
# Builds Talkover.app next to this script.
#
#   ./build.sh            build for this Mac, signed with your Apple Development
#                         certificate if you have one (keeps permissions across rebuilds)
#   ./build.sh --release  universal build (Apple Silicon + Intel), signed ad hoc,
#                         zipped to dist/Talkover-<version>.zip for a GitHub release
set -euo pipefail
cd "$(dirname "$0")"

VERSION="1.0.0"
BUILD_NUMBER="1"
RELEASE=false
[ "${1:-}" = "--release" ] && RELEASE=true

APP="Talkover.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

compile() {  # $1 = arch, $2 = output
  swiftc -O -swift-version 5 -parse-as-library \
    -target "$1-apple-macos15.0" \
    Sources/*.swift \
    -o "$2"
}

if $RELEASE; then
  TMP="$(mktemp -d)"
  compile arm64 "$TMP/Talkover-arm64"
  compile x86_64 "$TMP/Talkover-x86_64"
  lipo -create "$TMP/Talkover-arm64" "$TMP/Talkover-x86_64" -output "$APP/Contents/MacOS/Talkover"
else
  compile "$(uname -m)" "$APP/Contents/MacOS/Talkover"
fi

# App icon: Icon/icon.png (1024×1024, made by Icon/make_icon.swift) -> AppIcon.icns
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Icon/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Icon/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.rymameuri.talkover</string>
  <key>CFBundleName</key><string>Talkover</string>
  <key>CFBundleDisplayName</key><string>Talkover</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>Talkover</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Talkover records your microphone along with the screen.</string>
</dict>
</plist>
PLIST

if $RELEASE; then
  # Ad hoc: a personal development certificate adds nothing for other people's Macs.
  codesign --force --sign - "$APP"
  mkdir -p dist
  ZIP="dist/Talkover-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Built $ZIP"
else
  # Sign with your Apple Development certificate if there is one, so macOS remembers the
  # Screen Recording / Microphone permissions across rebuilds. Otherwise sign ad hoc.
  IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')"
  codesign --force --sign "${IDENTITY:--}" "$APP"
  echo "Built $APP"
fi

#!/bin/sh
# Builds PieMenu.app next to this script. Icons and the Material Symbols font are copied
# from Kando.app once, so the app keeps working if Kando is uninstalled later.
set -eu
cd "$(dirname "$0")"
KANDO_ASSETS=/Applications/Kando.app/Contents/Resources/app/.webpack/renderer/assets
APP=PieMenu.app
VERSION=$(cat VERSION)
mkdir -p assets
if [ ! -f assets/material-symbols-rounded.woff2 ]; then
  cp "$KANDO_ASSETS"/material-symbols-rounded.*.woff2 assets/material-symbols-rounded.woff2
  cp -R "$KANDO_ASSETS/icon-themes/kando" assets/kando-icons
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macos14 Sources/*.swift -o "$APP/Contents/MacOS/PieMenu"
cp -R assets/ "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.piemenu</string>
  <key>CFBundleName</key><string>PieMenu</string>
  <key>CFBundleExecutable</key><string>PieMenu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "built $APP"

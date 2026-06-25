#!/bin/sh
# Builds Stylus.app — a menu bar (LSUIElement) app bundle.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/Stylus.app"
MACOS="$APP/Contents/MacOS"

rm -rf "$APP"
mkdir -p "$MACOS"

swiftc -framework Cocoa -framework ApplicationServices \
  -F /System/Library/PrivateFrameworks -framework MultitouchSupport \
  "$DIR/main.swift" -o "$MACOS/Stylus"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>Stylus</string>
    <key>CFBundleExecutable</key>      <string>Stylus</string>
    <key>CFBundleIdentifier</key>      <string>com.chii.stylus</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key>         <string>1</string>
    <key>LSMinimumSystemVersion</key>  <string>13.0</string>
    <key>LSUIElement</key>             <true/>
</dict>
</plist>
PLIST

# Ad-hoc sign so the bundle has a stable identity for permission grants.
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $APP"

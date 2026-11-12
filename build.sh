#!/bin/bash
# Baut Notchy.app aus allen .swift-Dateien (braucht die Xcode Command Line Tools: xcode-select --install)
set -e
cd "$(dirname "$0")"
APP=Notchy.app
pkill -x Notchy 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -target arm64-apple-macos14.0 ./*.swift -o "$APP/Contents/MacOS/Notchy"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Notchy</string>
  <key>CFBundleIdentifier</key><string>local.notchy</string>
  <key>CFBundleName</key><string>Notchy</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Notchy zeigt und steuert Spotify und Apple Music.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Notchy zeigt verbundene Bluetooth-Geräte und deren Akkustand.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Notchy zeigt den Namen des aktuellen WLAN-Netzwerks.</string>
</dict>
</plist>
EOF

codesign --force --sign - "$APP"
open "$APP"

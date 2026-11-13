#!/bin/bash
# Baut Notchy.app aus allen .swift-Dateien (braucht die Xcode Command Line Tools: xcode-select --install)
set -e
cd "$(dirname "$0")"

# Fester Ort statt im Quellordner: Dock und Anmeldeobjekt zeigen darauf. Würde
# der App-Ordner bei jedem Build gelöscht und neu angelegt, verlören beide den
# Verweis (der Dock zeigt dann ein Fragezeichen).
APP="$HOME/Applications/Notchy.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

pkill -x Notchy 2>/dev/null || true
sleep 0.5

# Nur Inhalte ersetzen – der Ordner selbst bleibt bestehen.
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
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Notchy zeigt und steuert Spotify und Apple Music.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Notchy zeigt verbundene Bluetooth-Geräte und deren Akkustand.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Notchy zeigt den Namen des aktuellen WLAN-Netzwerks.</string>
</dict>
</plist>
EOF

cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Mit einer festen Identität signieren: bei einer Ad-hoc-Signatur ändert sich die
# Kennung mit jedem Build, und macOS entzieht der App dann die Freigabe für die
# Bedienungshilfen. Ohne Zertifikat bleibt nur die Ad-hoc-Signatur.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Apple Development|Developer ID Application/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
open "$APP"

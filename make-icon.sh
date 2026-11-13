#!/bin/bash
# Macht aus einem quadratischen PNG (am besten 1024×1024) das App-Icon.
# Aufruf: bash make-icon.sh mein-bild.png
set -e
cd "$(dirname "$0")"

SRC="${1:-}"
if [ -z "$SRC" ] || [ ! -f "$SRC" ]; then
  echo "Aufruf: bash make-icon.sh <bild.png>"
  exit 1
fi

SET=$(mktemp -d)/AppIcon.iconset
mkdir -p "$SET"
for s in 16 32 64 128 256 512; do
  sips -z "$s" "$s" "$SRC" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$SRC" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done

iconutil -c icns "$SET" -o AppIcon.icns
echo "AppIcon.icns geschrieben. Jetzt neu bauen: bash build.sh"

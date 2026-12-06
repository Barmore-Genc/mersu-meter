#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Mersu Meter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc \
  -O \
  -swift-version 5 \
  -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit \
  -framework SwiftUI \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/Mersu Meter"

cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1

echo "built $APP"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Mersu Meter.app"

./scripts/fetch-sparkle.sh

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

swiftc \
  -O \
  -swift-version 5 \
  -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit \
  -framework SwiftUI \
  -F Vendor \
  -framework Sparkle \
  -Xlinker -rpath \
  -Xlinker @executable_path/../Frameworks \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/Mersu Meter"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/Providers "$APP/Contents/Resources/Providers"
ditto Vendor/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
./scripts/sign-app.sh "$APP" -

echo "built $APP"

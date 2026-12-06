#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
APP="build/Mersu Meter.app"
# Two certificates share this name, so the identity is given by hash. This is the
# one valid to 2031.
IDENTITY="${METER_SIGN_IDENTITY:-403C02F25886401EA3A10D6B08034E2592D4599F}"
NOTARY_PROFILE="${NOTARY_PROFILE:-mersu-notary}"
DMG="dist/Mersu-Meter-$VERSION.dmg"

./scripts/build.sh

codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

rm -rf dist
mkdir -p dist
ditto -c -k --keepParent "$APP" dist/notarize.zip
xcrun notarytool submit dist/notarize.zip --keychain-profile "$NOTARY_PROFILE" --wait
rm -f dist/notarize.zip

xcrun stapler staple "$APP"
spctl -a -t exec -vv "$APP"

mkdir -p dist/dmg-root
ditto "$APP" "dist/dmg-root/Mersu Meter.app"
ln -s /Applications dist/dmg-root/Applications
hdiutil create -volname "Mersu Meter $VERSION" -srcfolder dist/dmg-root -ov -format UDZO -fs HFS+ "$DMG"
rm -rf dist/dmg-root

codesign --force --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
spctl -a -t open --context context:primary-signature -vv "$DMG"

echo "packaged $DMG"
shasum -a 256 "$DMG"

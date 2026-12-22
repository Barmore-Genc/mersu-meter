#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
case "${1:-}" in
    "") ;;
    --publish) PUBLISH=1 ;;
    *)
        echo "usage: $0 [--publish]" >&2
        exit 2
        ;;
esac

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
REPO="${GITHUB_REPO:-Barmore-Genc/mersu-meter}"
APP="build/Mersu Meter.app"
IDENTITY="${METER_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application: / { print $2; exit }')}"
NOTARY_PROFILE="${NOTARY_PROFILE:-mersu-notary}"
SPARKLE_ACCOUNT="dev.bgenc.mersu.meter"
DMG="dist/Mersu-Meter-$VERSION.dmg"

if [ -z "$IDENTITY" ]; then
    echo "A Developer ID Application signing identity is required to build a release." >&2
    exit 1
fi

# Notarization auth, in order of preference: App Store Connect API key, Apple ID +
# app-specific password (used by CI; store-credentials crashes on GitHub runners),
# otherwise the local keychain profile.
if [ -n "${NOTARIZE_API_KEY_PATH:-}" ]; then
    AUTH_ARGS=(-k "$NOTARIZE_API_KEY_PATH" -d "${NOTARIZE_API_KEY_ID:?set NOTARIZE_API_KEY_ID}")
    if [ -n "${NOTARIZE_API_KEY_ISSUER:-}" ]; then
        AUTH_ARGS+=(-i "$NOTARIZE_API_KEY_ISSUER")
    fi
elif [ -n "${NOTARIZE_APPLE_ID:-}" ]; then
    AUTH_ARGS=(--apple-id "$NOTARIZE_APPLE_ID" --team-id "${NOTARIZE_TEAM_ID:?set NOTARIZE_TEAM_ID}" --password "${NOTARIZE_PASSWORD:?set NOTARIZE_PASSWORD}")
else
    AUTH_ARGS=(-p "$NOTARY_PROFILE")
fi

./scripts/build.sh

./scripts/sign-app.sh "$APP" "$IDENTITY" --options runtime --timestamp
codesign --verify --deep --strict --verbose=2 "$APP"

rm -rf dist
mkdir -p dist
ditto -c -k --keepParent "$APP" dist/notarize.zip
xcrun notarytool submit dist/notarize.zip "${AUTH_ARGS[@]}" --wait
rm -f dist/notarize.zip

xcrun stapler staple "$APP"
spctl -a -t exec -vv "$APP"

mkdir -p dist/dmg-root
ditto "$APP" "dist/dmg-root/Mersu Meter.app"
ln -s /Applications dist/dmg-root/Applications
hdiutil create -volname "Mersu Meter $VERSION" -srcfolder dist/dmg-root -ov -format UDZO -fs HFS+ "$DMG"
rm -rf dist/dmg-root

codesign --force --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" "${AUTH_ARGS[@]}" --wait
xcrun stapler staple "$DMG"
spctl -a -t open --context context:primary-signature -vv "$DMG"

# The appcast is what Sparkle reads at the feed URL in Info.plist, and it is an
# asset of this release, so `releases/latest/download/appcast.xml` always points
# at the newest one. It carries the archive's EdDSA signature, which is why the
# key in the Keychain (or SPARKLE_PRIVATE_KEY_FILE) must be the one its
# SUPublicEDKey names.
if [ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]; then
    SPARKLE_ARGS=(--ed-key-file "$SPARKLE_PRIVATE_KEY_FILE")
else
    SPARKLE_ARGS=(--account "$SPARKLE_ACCOUNT")
fi

./Vendor/bin/generate_appcast dist \
    --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" \
    "${SPARKLE_ARGS[@]}"

echo "packaged $DMG"
shasum -a 256 "$DMG"

if [ "$PUBLISH" = 1 ]; then
    if ! gh release view "v$VERSION" --repo "$REPO" >/dev/null 2>&1; then
        gh release create "v$VERSION" \
            --repo "$REPO" \
            --title "Meter $VERSION" \
            --generate-notes \
            --draft
    fi
    gh release upload "v$VERSION" "$DMG" dist/appcast.xml --repo "$REPO" --clobber
    echo "uploaded $DMG and dist/appcast.xml to draft release v$VERSION: https://github.com/$REPO/releases/tag/v$VERSION"
else
    cat <<EOF

Publish both files, or the appcast never reaches the app:

  gh release create v$VERSION --title "Meter $VERSION" --generate-notes \\
      "$DMG" dist/appcast.xml
EOF
fi

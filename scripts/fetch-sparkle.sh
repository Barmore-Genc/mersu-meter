#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Pinned so a build cannot silently pick up a different Sparkle. The checksum is
# of the release archive, and a mismatch stops the build.
VERSION="2.10.1"
SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
VENDOR="Vendor"

if [ -d "$VENDOR/Sparkle.framework" ] && [ -x "$VENDOR/bin/sign_update" ]; then
    exit 0
fi

URL="https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "fetching Sparkle $VERSION"
curl -fsSL -o "$TMP/sparkle.tar.xz" "$URL"
echo "$SHA256  $TMP/sparkle.tar.xz" | shasum -a 256 -c - >/dev/null
tar -xf "$TMP/sparkle.tar.xz" -C "$TMP" \
    Sparkle.framework bin/sign_update bin/generate_keys bin/generate_appcast LICENSE

rm -rf "$VENDOR"
mkdir -p "$VENDOR/bin"
mv "$TMP/Sparkle.framework" "$VENDOR/Sparkle.framework"
mv "$TMP"/bin/* "$VENDOR/bin/"
mv "$TMP/LICENSE" "$VENDOR/LICENSE"
echo "Sparkle $VERSION in $VENDOR, not committed"

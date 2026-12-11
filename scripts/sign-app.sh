#!/bin/bash
set -euo pipefail

# Signs the app and everything Sparkle nests inside it, deepest first, because
# codesign seals a bundle only after its contents are final. build.sh calls this
# with an ad-hoc identity; release.sh with the Developer ID and its options.

APP="$1"
IDENTITY="$2"
shift 2
OPTIONS=("$@")

sign() {
    if [ ${#OPTIONS[@]} -gt 0 ]; then
        codesign --force --sign "$IDENTITY" "${OPTIONS[@]}" "$1" 2>/dev/null
    else
        codesign --force --sign "$IDENTITY" "$1" 2>/dev/null
    fi
}

FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$FRAMEWORK" ]; then
    for item in "$FRAMEWORK/Versions/B/XPCServices/"*.xpc; do
        [ -e "$item" ] && sign "$item"
    done
    sign "$FRAMEWORK/Versions/B/Updater.app"
    sign "$FRAMEWORK/Versions/B/Autoupdate"
    sign "$FRAMEWORK"
fi

sign "$APP"

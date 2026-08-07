#!/bin/bash
#
# Builds Meetingly.app from the Swift package.
#
# SwiftPM produces a bare executable; macOS needs a bundle with an Info.plist for
# TCC to attribute permissions and show usage strings. This assembles that bundle,
# then signs it. Without a Developer ID certificate it signs ad-hoc, which is enough
# to run and test locally but not to distribute (see release.sh).
#
# Usage:
#   Scripts/build-app.sh [debug|release]
#
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT/.build/$CONFIG"
APP="$ROOT/dist/Meetingly.app"

SHORT_VERSION="$(sed -n 's/^## \[\([0-9.]*\)\].*/\1/p' "$ROOT/CHANGELOG.md" 2>/dev/null | head -1)"
SHORT_VERSION="${SHORT_VERSION:-0.1.0}"
BUILD_VERSION="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"

echo "==> Building Meetingly $SHORT_VERSION ($BUILD_VERSION) [$CONFIG]"
cd "$ROOT"
swift build -c "$CONFIG" --product Meetingly

# The bundle is always rebuilt from scratch. Copying a new executable into an
# already-signed bundle and re-signing leaves the signature inconsistent, and macOS
# then silently delivers no audio even though the permissions still read as granted.
echo "==> Assembling app bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BUILD_DIR/Meetingly" "$APP/Contents/MacOS/Meetingly"

sed -e "s/__SHORT_VERSION__/$SHORT_VERSION/" \
    -e "s/__BUILD_VERSION__/$BUILD_VERSION/" \
    "$ROOT/Resources/Info.plist" > "$APP/Contents/Info.plist"

printf 'APPL????' > "$APP/Contents/PkgInfo"

# SwiftPM emits resource bundles for dependencies that declare them (KeyboardShortcuts
# ships localizations). They must sit next to the executable to be found at runtime.
for bundle in "$BUILD_DIR"/*.bundle; do
    [ -e "$bundle" ] || continue
    cp -R "$bundle" "$APP/Contents/Resources/"
done

if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

echo "==> Signing"
IDENTITY="${MEETINGLY_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep 'Developer ID Application' | head -1 | sed 's/.*"\(.*\)"/\1/' || true)"
fi

if [ -n "$IDENTITY" ]; then
    echo "    identity: $IDENTITY (hardened runtime)"
    codesign --force --deep --options runtime --timestamp \
        --entitlements "$ROOT/Resources/Meetingly.entitlements" \
        --sign "$IDENTITY" "$APP"
else
    # Ad-hoc signing still gives the bundle a stable identity, which is what TCC
    # keys permission grants against. Without it, every rebuild re-prompts.
    echo "    no Developer ID certificate found - signing ad-hoc (local testing only)"
    codesign --force --deep \
        --entitlements "$ROOT/Resources/Meetingly.entitlements" \
        --sign - "$APP"
fi

codesign --verify --verbose=2 "$APP" 2>&1 | sed 's/^/    /'

echo "==> Built $APP"
du -sh "$APP" | sed 's/^/    /'

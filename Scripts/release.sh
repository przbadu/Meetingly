#!/bin/bash
#
# Builds, signs, notarizes, and packages Meetingly for direct download (FR-53).
#
# Requires:
#   MEETINGLY_SIGN_IDENTITY   "Developer ID Application: Your Name (TEAMID)"
#   MEETINGLY_NOTARY_PROFILE  a notarytool keychain profile, created once with:
#                             xcrun notarytool store-credentials meetingly \
#                               --apple-id you@example.com --team-id TEAMID \
#                               --password <app-specific-password>
#
# Optional:
#   MEETINGLY_UPDATE_KEY      path to the Ed25519 private key used to sign the DMG
#                             for the update feed. Generate a key pair with:
#                             Scripts/generate-update-key.swift
#
# Without credentials this still produces an unnotarized DMG for local testing and
# says so, rather than pretending it is releasable.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
APP="$DIST/Meetingly.app"

SHORT_VERSION="$(sed -n 's/^## \[\([0-9.]*\)\].*/\1/p' "$ROOT/CHANGELOG.md" | head -1)"
SHORT_VERSION="${SHORT_VERSION:-0.1.0}"
DMG="$DIST/Meetingly-$SHORT_VERSION.dmg"

echo "==> Preflight"
if ! swift test 2>&1 | tail -3 | grep -q "0 failures"; then
    echo "    tests are not green - refusing to build a release" >&2
    exit 1
fi
echo "    tests green"

"$ROOT/Scripts/build-app.sh" release

if [ -z "${MEETINGLY_SIGN_IDENTITY:-}" ] \
   && ! security find-identity -v -p codesigning 2>/dev/null | grep -q 'Developer ID Application'; then
    echo
    echo "==> WARNING: no Developer ID certificate"
    echo "    The app is ad-hoc signed. Gatekeeper will block it on other Macs."
    echo "    This DMG is for local testing only."
    NOTARIZE=0
else
    NOTARIZE=1
fi

echo "==> Building DMG"
rm -f "$DMG"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Meetingly" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "    $DMG ($(du -h "$DMG" | cut -f1))"

if [ "$NOTARIZE" = "1" ] && [ -n "${MEETINGLY_NOTARY_PROFILE:-}" ]; then
    echo "==> Notarizing"
    IDENTITY="${MEETINGLY_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
        | grep 'Developer ID Application' | head -1 | sed 's/.*"\(.*\)"/\1/')}"
    codesign --force --sign "$IDENTITY" --timestamp "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$MEETINGLY_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    echo "==> Verifying Gatekeeper acceptance"
    spctl -a -t open --context context:primary-signature -vvv "$DMG"
else
    echo "==> Skipping notarization (set MEETINGLY_NOTARY_PROFILE to enable)"
fi

if [ -n "${MEETINGLY_UPDATE_KEY:-}" ] && [ -f "$MEETINGLY_UPDATE_KEY" ]; then
    echo "==> Signing for the update feed"
    SIGNATURE="$(swift "$ROOT/Scripts/sign-update.swift" "$MEETINGLY_UPDATE_KEY" "$DMG")"
    LENGTH="$(stat -f%z "$DMG")"
    cat > "$DIST/appcast-entry.xml" <<XML
    <item>
      <title>Version $SHORT_VERSION</title>
      <pubDate>$(date -R)</pubDate>
      <description><![CDATA[$(sed -n '/^## \['"$SHORT_VERSION"'\]/,/^## \[/p' "$ROOT/CHANGELOG.md" | tail -n +2 | head -n -1)]]></description>
      <sparkle:minimumSystemVersion>14.4</sparkle:minimumSystemVersion>
      <enclosure url="https://meetingly.app/downloads/$(basename "$DMG")"
                 sparkle:version="$SHORT_VERSION"
                 sparkle:shortVersionString="$SHORT_VERSION"
                 sparkle:edSignature="$SIGNATURE"
                 length="$LENGTH"
                 type="application/octet-stream"/>
    </item>
XML
    echo "    appcast entry written to $DIST/appcast-entry.xml"
else
    echo "==> Skipping update signature (set MEETINGLY_UPDATE_KEY to enable)"
fi

echo
echo "==> Done: $DMG"

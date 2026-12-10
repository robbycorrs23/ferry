#!/bin/bash
# Builds dist/Ferry.app and dist/Ferry-<version>.zip
#   SIGN_IDENTITY="Developer ID Application: ..."  sign with a real certificate (default: ad-hoc)
#   NOTARIZE=1                                     notarize using the App Store Connect API key
#   NOTARY_PROFILE=name                            ...or a stored notarytool profile instead
#   ARCHS="arm64"                                  build a single architecture (default: universal)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
VERSION="$(cat VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
ARCHS="${ARCHS:-arm64 x86_64}"
DIST="$ROOT/dist"
APP="$DIST/Ferry.app"

ARCH_FLAGS=()
for a in $ARCHS; do ARCH_FLAGS+=(--arch "$a"); done

echo "==> Building Ferry $VERSION ($ARCHS)"
swift build -c release "${ARCH_FLAGS[@]}"
BIN_DIR="$(swift build -c release "${ARCH_FLAGS[@]}" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Ferry" "$APP/Contents/MacOS/Ferry"
UPDATE_URL="${UPDATE_URL:-$(cat UPDATE_URL 2>/dev/null || true)}"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s|__UPDATE_URL__|$UPDATE_URL|" Resources/Info.plist > "$APP/Contents/Info.plist"

if [ ! -f Resources/AppIcon.icns ]; then
  echo "==> Rendering icon"
  TMP="$(mktemp -d)"
  swift scripts/make-icon.swift "$TMP/icon.png"
  mkdir -p "$TMP/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$TMP"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Default to the Developer ID certificate in the keychain if there is one.
DEFAULT_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -nE 's/.*"(Developer ID Application: [^"]+)".*/\1/p' | head -1)"
IDENTITY="${SIGN_IDENTITY:-${DEFAULT_ID:--}}"
echo "==> Signing ($IDENTITY)"
if [ "$IDENTITY" = "-" ]; then
  codesign --force --options runtime --timestamp=none --sign - "$APP"
else
  # Developer ID: hardened runtime + secure timestamp are required for notarization.
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  codesign --verify --strict --deep --verbose=2 "$APP"
fi

ZIP="$DIST/Ferry-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

if [ -n "${NOTARY_PROFILE:-}" ] || [ "${NOTARIZE:-0}" = "1" ]; then
  echo "==> Notarizing"
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
  else
    # App Store Connect API key (same one scripts/asc.swift uses).
    [ -f scripts/asc.local ] && source scripts/asc.local
    KEY_ID="${ASC_KEY_ID:?Set ASC_KEY_ID (or put it in scripts/asc.local)}"
    : "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID (or put it in scripts/asc.local)}"
    NOTARY_AUTH=(--key "$HOME/.appstoreconnect/private_keys/AuthKey_${KEY_ID}.p8" --key-id "$KEY_ID" --issuer "$ASC_ISSUER_ID")
  fi
  xcrun notarytool submit "$ZIP" "${NOTARY_AUTH[@]}" --wait
  xcrun stapler staple "$APP"
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"
  echo "==> Gatekeeper check"
  spctl --assess --type execute -vv "$APP"
fi

SHA="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
NOTES="${NOTES:-$(cat RELEASE_NOTES 2>/dev/null || true)}"
DOWNLOAD_BASE="${DOWNLOAD_BASE:-$(dirname "$UPDATE_URL" 2>/dev/null)}"
/usr/bin/python3 - "$VERSION" "$DOWNLOAD_BASE/Ferry-$VERSION.zip" "$SHA" "$NOTES" > "$DIST/latest.json" <<'PY'
import json, sys
v, url, sha, notes = sys.argv[1:5]
print(json.dumps({"version": v, "url": url, "sha256": sha, "notes": notes, "minimumSystemVersion": "14.0"}, indent=2))
PY

echo "==> Done"
echo "    App: $APP"
echo "    Zip: $ZIP ($(du -h "$ZIP" | cut -f1))"

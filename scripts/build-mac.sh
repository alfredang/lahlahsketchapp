#!/bin/bash
# Builds the Mac app (the iPad app's own source, through Mac Catalyst) for the GitHub release:
#   release/LahLah-Sketch.dmg   the download
#   release/LahLah-Sketch.zip   what an installed app fetches to update itself (Mac/MacUpdater.swift)
#   release/latest-mac.json     tells it the version, size and checksum of the zip
# Signed with Developer ID, notarized and stapled, for Apple silicon and Intel. Run it on the Mac that holds the
# signing key. Settings come from the environment, with this team's defaults; nothing secret is in this file.
set -euo pipefail
cd "$(dirname "$0")/.."

KEYCHAIN="${SIGNING_KEYCHAIN:-$HOME/Library/Keychains/tia-signing.keychain-db}"
# Two certificates share one name, so sign by SHA-1. The profile below belongs to this one.
IDENTITY="${DEVID_SHA1:-556D9C3C4A651A3F8A19EB6700D6957A2A040AB2}"
PASS_FILE="$HOME/.config/tertiary/ios-signing/keychain.pass"
PROFILE="${MAC_PROFILE:-$HOME/.config/tertiary/mac-profiles/lahlah-sketch-mac.provisionprofile}"
KEY_ID="${APPLE_API_KEY_ID:-YQHNLVGDWK}"
ISSUER="${APPLE_API_ISSUER:-f026f849-65f1-4ca4-9d49-1b6764131f40}"
KEY="${APPLE_API_KEY:-$HOME/.appstoreconnect/private_keys/AuthKey_$KEY_ID.p8}"
ENTITLEMENTS=Sketchbook/App/SketchbookMacRelease.entitlements
OUT="${OUT:-release}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

[ -f "$KEY" ] || { echo "ERROR: no App Store Connect key at $KEY, so the app cannot be notarized."; exit 1; }
[ -f "$PROFILE" ] || { echo "ERROR: no Developer ID profile at $PROFILE (ASC API, profileType MAC_CATALYST_APP_DIRECT)."; exit 1; }
[ -f "$PASS_FILE" ] && security unlock-keychain -p "$(cat "$PASS_FILE")" "$KEYCHAIN"
export PATH="$PWD/scripts/codesign-retry:$PATH"     # retries when the timestamp server is slow

xcodegen generate
# BUILD_NUMBER makes an older copy, to try an update with.
xcodebuild -project Sketchbook.xcodeproj -scheme Sketchbook -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' -derivedDataPath "$WORK/dd" \
  ${BUILD_NUMBER:+CURRENT_PROJECT_VERSION=$BUILD_NUMBER} \
  ONLY_ACTIVE_ARCH=NO ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
  build > "$WORK/build.log" 2>&1 || { grep -E 'error:' "$WORK/build.log" | sort -u; tail -5 "$WORK/build.log"; exit 1; }

APP="$WORK/LahLah Sketch.app"
ditto "$WORK/dd/Build/Products/Release-maccatalyst/Sketchbook.app" "$APP"
cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
xattr -cr "$APP"
sign() { codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" --timestamp --options runtime "$@"; }
# Inside out: anything nested first, then the app with its entitlements.
find "$APP/Contents" \( -name '*.framework' -o -name '*.dylib' -o -name '*.bundle' -path '*/Frameworks/*' \) -depth -print0 | while IFS= read -r -d '' item; do sign "$item"; done
sign --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"

notarize() { xcrun notarytool submit "$1" --key "$KEY" --key-id "$KEY_ID" --issuer "$ISSUER" --wait --timeout 30m | tee "$WORK/notary.log"; grep -q 'status: Accepted' "$WORK/notary.log"; }
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
notarize "$WORK/notarize.zip"
xcrun stapler staple "$APP"

mkdir -p "$OUT"
rm -f "$OUT/LahLah-Sketch.dmg" "$OUT/LahLah-Sketch.zip" "$OUT/latest-mac.json"
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/LahLah Sketch.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -volname "LahLah Sketch" -srcfolder "$WORK/dmg" -format UDZO -fs HFS+ -ov "$OUT/LahLah-Sketch.dmg" >/dev/null
codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" --timestamp "$OUT/LahLah-Sketch.dmg"
notarize "$OUT/LahLah-Sketch.dmg"
xcrun stapler staple "$OUT/LahLah-Sketch.dmg"
ditto -c -k --keepParent "$APP" "$OUT/LahLah-Sketch.zip"

# Check what will really be downloaded.
ditto -x -k "$OUT/LahLah-Sketch.zip" "$WORK/check"
GOT="$WORK/check/LahLah Sketch.app"
codesign --verify --deep --strict "$GOT"
xcrun stapler validate "$GOT"
spctl -a -vv -t exec "$GOT"
spctl -a -vv -t install "$OUT/LahLah-Sketch.dmg"
codesign -d --entitlements - "$GOT" 2>/dev/null | grep -q ubiquity-container-identifiers || { echo "ERROR: the iCloud entitlement is missing."; exit 1; }
lipo -archs "$GOT/Contents/MacOS/Sketchbook"

python3 - "$GOT/Contents/Info.plist" "$OUT" <<'PY'
import hashlib, json, plistlib, sys
info = plistlib.load(open(sys.argv[1], 'rb'))
data = open(sys.argv[2] + '/LahLah-Sketch.zip', 'rb').read()
json.dump({'version': info['CFBundleShortVersionString'], 'build': int(info['CFBundleVersion']), 'file': 'LahLah-Sketch.zip',
           'sha256': hashlib.sha256(data).hexdigest(), 'size': len(data), 'minimumMacOS': info['LSMinimumSystemVersion']},
          open(sys.argv[2] + '/latest-mac.json', 'w'), indent=1)
PY
cat "$OUT/latest-mac.json"; echo
shasum -a 256 "$OUT/LahLah-Sketch.dmg"

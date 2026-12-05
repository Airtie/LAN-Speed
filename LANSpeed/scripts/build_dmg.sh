#!/bin/bash
# Builds a universal Release app, signs it and packages a styled DMG.
#
#   ./scripts/build_dmg.sh                                   ad-hoc signed (local use)
#   SIGN_ID="Developer ID Application: Name (TEAMID)" \
#   NOTARY_PROFILE=my-profile ./scripts/build_dmg.sh         signed and notarised
#
# Create the notary profile once: xcrun notarytool store-credentials my-profile
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="${PROJECT:-$ROOT/LANSpeed.xcodeproj}"
SCHEME="${SCHEME:-LANSpeed}"
APP_NAME="${APP_NAME:-LANSpeed}"
VOLUME="${VOLUME:-LAN Speed}"
SIGN_ID="${SIGN_ID:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
ENTITLEMENTS="$ROOT/Config/LANSpeed.entitlements"
BUILD="$ROOT/build"
DIST="$ROOT/dist"

[[ "$(uname)" == "Darwin" ]] || { echo "Run this on macOS." >&2; exit 1; }
[[ -d "$PROJECT" ]] || { echo "No project at $PROJECT. See README, step 1." >&2; exit 1; }
[[ ! -e "/Volumes/$VOLUME" ]] || { echo "Eject the mounted \"$VOLUME\" volume first." >&2; exit 1; }

rm -rf "$BUILD" "$DIST"
mkdir -p "$BUILD" "$DIST"

echo "==> Building universal Release"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination "generic/platform=macOS" -derivedDataPath "$BUILD/DerivedData" \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    clean build

APP="$BUILD/DerivedData/Build/Products/Release/$APP_NAME.app"
[[ -d "$APP" ]] || { echo "Build produced no app at $APP" >&2; exit 1; }

ARCH_LIST="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
echo "==> Architectures: $ARCH_LIST"
[[ "$ARCH_LIST" == *arm64* && "$ARCH_LIST" == *x86_64* ]] || { echo "Not a universal binary." >&2; exit 1; }

echo "==> Signing"
SIGN_ARGS=(--force --sign "$SIGN_ID" --options runtime --entitlements "$ENTITLEMENTS")
[[ "$SIGN_ID" == "-" ]] || SIGN_ARGS+=(--timestamp)
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "==> Creating disk image"
STAGE="$BUILD/stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"

RW="$BUILD/rw.dmg"
DMG="$DIST/$APP_NAME.dmg"
hdiutil create -volname "$VOLUME" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW"
hdiutil attach "$RW" -readwrite -noverify -noautoopen
trap 'hdiutil detach "/Volumes/$VOLUME" -force >/dev/null 2>&1 || true' EXIT

# Finder layout. Needs Automation permission; the DMG still works without it.
osascript <<APPLESCRIPT || echo "warning: could not style the window (allow Terminal to control Finder)"
tell application "Finder"
    tell disk "$VOLUME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set bounds of container window to {200, 150, 800, 530}
        set opts to icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 112
        set position of item "$APP_NAME.app" of container window to {160, 180}
        set position of item "Applications" of container window to {440, 180}
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT

sync
for attempt in 1 2 3 4 5; do
    hdiutil detach "/Volumes/$VOLUME" && break
    [[ $attempt -lt 5 ]] || { echo "Could not eject the image." >&2; exit 1; }
    sleep 2
done
trap - EXIT

hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG"

if [[ "$SIGN_ID" != "-" ]]; then
    codesign --force --sign "$SIGN_ID" --timestamp "$DMG"
    if [[ -n "$NOTARY_PROFILE" ]]; then
        echo "==> Notarising"
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$DMG"
        xcrun stapler validate "$DMG"
    fi
fi

hdiutil verify "$DMG"
echo "==> Done: $DMG"

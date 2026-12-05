#!/bin/bash
# Builds LAN Speed on this Mac and installs it. Needs Xcode. No Homebrew, no project file.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
LOG="$HOME/Desktop/lanspeed-build.log"
fail() { echo; echo "STOPPED: $1" >&2; exit 1; }

[[ "$(uname)" == "Darwin" ]] || fail "This installer only runs on a Mac."
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ]] || fail "macOS 15 or later is required."
[[ -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -version >/dev/null 2>&1 || fail "Install Xcode from the App Store, open it once, accept the licence, then run this again."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/LANSpeed.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Building (this can take a few minutes)..."
xcrun --sdk macosx swiftc -swift-version 6 -O -parse-as-library \
    -target "$(uname -m)-apple-macos15.0" -module-name LANSpeed \
    "$ROOT"/LANSpeed/*.swift -o "$APP/Contents/MacOS/LANSpeed" >"$LOG" 2>&1 \
    || { grep "error:" "$LOG" | head -20; fail "The build failed. Send the file $LOG back to Claude."; }

sed -e 's/$(DEVELOPMENT_LANGUAGE)/en/' -e 's/$(EXECUTABLE_NAME)/LANSpeed/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.example.LANSpeed/' -e 's/$(PRODUCT_NAME)/LANSpeed/' \
    -e 's/$(MARKETING_VERSION)/1.0.0/' -e 's/$(CURRENT_PROJECT_VERSION)/1/' \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/15.0/' "$ROOT/Config/Info.plist" > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
cp "$ROOT/Config/AppIcon.icns" "$APP/Contents/Resources/"

codesign --force --sign - --options runtime --entitlements "$ROOT/Config/LANSpeed.entitlements" "$APP"

DEST="/Applications"
[[ -w "$DEST" ]] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
pgrep -x LANSpeed >/dev/null && fail "Quit LAN Speed first, then run this again."
rm -rf "$DEST/LANSpeed.app"
ditto "$APP" "$DEST/LANSpeed.app"

rm -f "$LOG"
echo "Installed to $DEST/LANSpeed.app"
open "$DEST/LANSpeed.app"

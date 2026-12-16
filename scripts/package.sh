#!/usr/bin/env bash
#
# Build mTerm as a distributable macOS app + .dmg.
#
#   scripts/package.sh [version]
#
# version defaults to the latest git tag (or 0.0.0). A leading "v" is stripped,
# so `scripts/package.sh v0.1.0` and `scripts/package.sh 0.1.0` are equivalent.
#
# Output: build/mTerm-<version>.dmg  (drag mTerm.app into Applications)
#
# Signing: if the stable self-signed identity "$MTERM_SIGN_IDENTITY" (default
# "mTerm Self-Signed") exists in the keychain it is used, so macOS keeps
# previously granted permissions across updates. Run scripts/create-signing-cert.sh
# once to create it; otherwise the build falls back to ad-hoc signing (which makes
# macOS re-prompt for permissions after every update). Either way the app is NOT
# notarized: on first open, right-click the app and choose "Open" (or allow it in
# System Settings > Privacy & Security).
set -euo pipefail

APP_NAME="mTerm"
BUNDLE_ID="com.luanzt.mterm"
MIN_MACOS="14.0"
SPARKLE_FEED_URL="https://raw.githubusercontent.com/luanzt/mTerm/main/appcast.xml"
SPARKLE_PUBLIC_KEY="LzG6J9ahpYdZHqj/wzaotCscwjxGcVnN6zfv10dqqsU="

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-$(git describe --tags --abbrev=0 2>/dev/null || echo 0.0.0)}"
VERSION="${VERSION#v}"

BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/$APP_NAME.app"
DMG="$BUILD_DIR/$APP_NAME-$VERSION.dmg"

echo "==> Building $APP_NAME $VERSION (release)"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"
SPARKLE_FRAMEWORK="$BIN_DIR/Sparkle.framework"
RESOURCE_BUNDLE="$BIN_DIR/${APP_NAME}_${APP_NAME}.bundle"
HELPER_EXECUTABLE="mterm-session-host"
HELPER_BIN="$BIN_DIR/$HELPER_EXECUTABLE"
[ -x "$BIN" ] || { echo "error: binary not found at $BIN" >&2; exit 1; }
[ -x "$HELPER_BIN" ] || { echo "error: session helper not found at $HELPER_BIN" >&2; exit 1; }
[ -d "$SPARKLE_FRAMEWORK" ] || {
    echo "error: Sparkle.framework not found at $SPARKLE_FRAMEWORK" >&2
    exit 1
}
[ -d "$RESOURCE_BUNDLE" ] || {
    echo "error: resource bundle not found at $RESOURCE_BUNDLE" >&2
    exit 1
}

echo "==> Assembling $APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
# SwiftPM resources (the sidebar's Nerd Font); SidebarFont loads them from here.
ditto "$RESOURCE_BUNDLE" "$APP/Contents/Resources/$(basename "$RESOURCE_BUNDLE")"
install_name_tool -add_rpath "@executable_path/../Frameworks" \
    "$APP/Contents/MacOS/$APP_NAME"

# The session helper ("Keep Terminals Running"): a background app bundle with
# the app's own bundle identifier, signed below with the same identity and
# identifier so its designated requirement equals the app's (macOS privacy
# grants then apply to shells it hosts). The app clones it out of the bundle
# and starts the clone with launchd, so a Sparkle update never replaces a
# running helper.
HELPER_APP="$APP/Contents/Helpers/mTerm Sessions.app"
mkdir -p "$HELPER_APP/Contents/MacOS"
cp "$HELPER_BIN" "$HELPER_APP/Contents/MacOS/$HELPER_EXECUTABLE"
cat > "$HELPER_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>mTerm Sessions</string>
    <key>CFBundleDisplayName</key><string>mTerm Sessions</string>
    <key>CFBundleExecutable</key><string>$HELPER_EXECUTABLE</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>SUFeedURL</key><string>$SPARKLE_FEED_URL</string>
    <key>SUPublicEDKey</key><string>$SPARKLE_PUBLIC_KEY</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUScheduledCheckInterval</key><integer>86400</integer>
    <key>NSMicrophoneUsageDescription</key><string>mTerm uses the microphone for voice dictation into terminal panes. Speech is transcribed on this Mac.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>mTerm transcribes your voice dictation on this Mac.</string>
</dict>
</plist>
PLIST

# Optional app icon: drop an AppIcon.icns at packaging/AppIcon.icns to embed it.
if [ -f "$ROOT/packaging/AppIcon.icns" ]; then
    cp "$ROOT/packaging/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" \
        "$APP/Contents/Info.plist" >/dev/null
    echo "    embedded packaging/AppIcon.icns"
fi

echo "==> Code-signing"
SIGN_IDENTITY="${MTERM_SIGN_IDENTITY:-mTerm Self-Signed}"
# Nested code first (the helper, with the app's identifier), then the outer
# app without --deep so nested signatures are preserved, not re-made.
if security find-identity -p codesigning 2>/dev/null | grep -qF "$SIGN_IDENTITY"; then
    echo "    using stable identity: $SIGN_IDENTITY"
    SIGNER="$SIGN_IDENTITY"
else
    echo "    WARNING: signing identity '$SIGN_IDENTITY' not found; using ad-hoc." >&2
    echo "    Ad-hoc builds get a new code identity every release, so macOS" >&2
    echo "    re-prompts for Accessibility/Full Disk/folder permissions after" >&2
    echo "    each update. Run scripts/create-signing-cert.sh once to fix this." >&2
    echo "    The session helper ships but stays unused: an ad-hoc app's" >&2
    echo "    requirement is a cdhash no helper copy can match, so" >&2
    echo "    'Keep Terminals Running' falls back to in-process terminals." >&2
    SIGNER="-"
fi
codesign --force --sign "$SIGNER" --identifier "$BUNDLE_ID" "$HELPER_APP"
codesign --force --sign "$SIGNER" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --verify --strict --verbose=2 "$HELPER_APP"
if [ "$SIGNER" != "-" ]; then
    APP_REQUIREMENT="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')"
    HELPER_REQUIREMENT="$(codesign -d -r- "$HELPER_APP" 2>&1 | sed -n 's/^designated => //p')"
    if [ -z "$APP_REQUIREMENT" ] || [ "$APP_REQUIREMENT" != "$HELPER_REQUIREMENT" ]; then
        echo "error: session helper's designated requirement differs from the app's" >&2
        echo "    app:    $APP_REQUIREMENT" >&2
        echo "    helper: $HELPER_REQUIREMENT" >&2
        exit 1
    fi
    echo "    helper requirement matches: $APP_REQUIREMENT"
fi

echo "==> Building $(basename "$DMG")"
STAGE="$BUILD_DIR/dmg-stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$STAGE" \
    -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo
echo "Done: $DMG"
echo
echo "Publish it as a GitHub Release:"
echo "  git tag v$VERSION && git push origin v$VERSION"
echo "  gh release create v$VERSION \"$DMG\" --generate-notes"

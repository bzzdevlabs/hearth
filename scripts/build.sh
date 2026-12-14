#!/bin/zsh
# Build Hearth.app with Command Line Tools only (no Xcode).
# The macOS 27 SDK needs the SwiftUI macro plugin that ships only with Xcode, so build against 26.x.
set -e
cd "$(dirname "$0")/.."
# HEARTH_VERSION sets the version written into the app (default 0.1.0); HEARTH_SDK picks the SDK.
VERSION=${HEARTH_VERSION:-0.1.0}
BUILD_NUMBER=${HEARTH_BUILD:-1}
LINK=()
if [ -n "$HEARTH_SDK" ]; then
  export SDKROOT="$HEARTH_SDK"
elif [[ "$(xcode-select -p 2>/dev/null)" == /Library/Developer/CommandLineTools* ]]; then
  # Command Line Tools only: pin the newest macOS 26 SDK. With Xcode selected, its own default SDK is used.
  SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
  [ -d "$SDK" ] || SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | tail -1)
  [ -d "$SDK" ] && export SDKROOT="$SDK"
  # Without Xcode the linker records the deployment target (14.0) as the SDK version, and macOS then
  # draws the app in its pre-26 look. Record the real SDK version, as an Xcode build does, so a local
  # build looks like the released one.
  SDKVER=$(plutil -extract Version raw "$SDK/SDKSettings.json" 2>/dev/null || true)
  [ -n "$SDKVER" ] && LINK=(-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDKVER")
fi
rm -f .build/release/Hearth
swift build -c release $LINK 2>&1 | grep -vE "^\[|^Building|warning: unre" || true
BIN=.build/release/Hearth
[ -x "$BIN" ] || { echo "build failed"; exit 1; }

APP=build/Hearth.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Hearth"
[ -f scripts/Hearth.icns ] && cp scripts/Hearth.icns "$APP/Contents/Resources/Hearth.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Hearth</string>
    <key>CFBundleDisplayName</key><string>Hearth</string>
    <key>CFBundleIdentifier</key><string>local.hearth.app</string>
    <key>CFBundleExecutable</key><string>Hearth</string>
    <key>CFBundleIconFile</key><string>Hearth</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
</dict>
</plist>
PLIST
strip -x "$APP/Contents/MacOS/Hearth" 2>/dev/null || true
codesign --force --sign - "$APP" 2>/dev/null
echo "built $APP $VERSION ($(du -sh "$APP" | cut -f1))"

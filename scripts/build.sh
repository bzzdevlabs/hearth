#!/bin/zsh
# Build Hearth.app with Command Line Tools only (no Xcode).
# The macOS 27 SDK needs the SwiftUI macro plugin that ships only with Xcode, so build against 26.x.
set -e
cd "$(dirname "$0")/.."
SDK=${HEARTH_SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}
[ -d "$SDK" ] || SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk | tail -1)
SDKROOT="$SDK" swift build -c release 2>&1 | grep -vE "^\[|^Building|warning: unre" || true
BIN=.build/release/Hearth
[ -x "$BIN" ] || { echo "build failed"; exit 1; }

APP=build/Hearth.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Hearth"
[ -f scripts/Hearth.icns ] && cp scripts/Hearth.icns "$APP/Contents/Resources/Hearth.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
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
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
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
echo "built $APP ($(du -sh "$APP" | cut -f1))"

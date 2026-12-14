#!/bin/zsh
# Package build/Hearth.app as a disk image and an installer package.
#   scripts/package.sh [version]   -> dist/Hearth-<version>-<arch>.dmg, dist/Hearth-<version>-<arch>.pkg, dist/SHA256SUMS.txt
# <arch> is read from the built binary: arm64, x86_64, or universal when it holds both.
# Run scripts/build.sh first (with the same HEARTH_VERSION).
set -e
cd "$(dirname "$0")/.."
APP=build/Hearth.app
[ -d "$APP" ] || { echo "build/Hearth.app is missing: run scripts/build.sh first"; exit 1; }
VERSION=${1:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")}
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
codesign --verify --deep --strict "$APP"
ARCHS=$(lipo -archs "$APP/Contents/MacOS/Hearth")
case "$ARCHS" in
  *arm64*x86_64*|*x86_64*arm64*) ARCH=universal ;;
  *) ARCH=${ARCHS// /-} ;;
esac
NAME="Hearth-$VERSION-$ARCH"

rm -rf dist
mkdir -p dist
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Disk image: the app next to a shortcut to /Applications.
mkdir "$WORK/dmg"
ditto --norsrc --noextattr "$APP" "$WORK/dmg/Hearth.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "Hearth $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO -ov "dist/$NAME.dmg"

# Installer package: puts Hearth.app in /Applications. Relocation is switched off, otherwise the
# installer would overwrite a copy of the app found elsewhere on the disk instead.
mkdir "$WORK/root"
# Extended attributes are left behind (quarantine, Finder data). macOS itself re-adds
# com.apple.provenance, which pkgbuild carries as "._" entries that the installer turns back into attributes.
ditto --norsrc --noextattr "$APP" "$WORK/root/Hearth.app"
codesign --verify --deep --strict "$WORK/root/Hearth.app"
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$WORK/components.plist"
pkgbuild --quiet --root "$WORK/root" --component-plist "$WORK/components.plist" \
  --install-location /Applications --identifier "$ID" --version "$VERSION" "dist/$NAME.pkg"

(cd dist && shasum -a 256 Hearth-* > SHA256SUMS.txt)
ls -lh dist | awk 'NR>1 {print $5, $9}'

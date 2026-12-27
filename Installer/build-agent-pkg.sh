#!/bin/sh
# Builds SyphonBridgeAgent-<version>.pkg, which installs the bridge agent that lets sandboxed
# apps exchange frames with apps using stock Syphon, without any app having to install it.
#
#   Installer/build-agent-pkg.sh [output directory]
#
# Environment, all optional:
#   APP_IDENTITY        "Developer ID Application: ..." to sign the bridge (otherwise ad-hoc)
#   INSTALLER_IDENTITY  "Developer ID Installer: ..." to sign the package (otherwise unsigned)
#   KEYCHAIN            keychain holding those identities
#   APPLE_ID, APPLE_APP_PASSWORD, APPLE_TEAM_ID
#                       an Apple ID, an app-specific password for it (made at account.apple.com)
#                       and the Developer ID team's ID, to notarize and staple the package
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/build}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$ROOT/Bridge/Info.plist")
IDENTIFIER="info.v002.Syphon.Bridge.Agent.pkg"

echo "== Building SyphonBridge $VERSION"
xcodebuild -project "$ROOT/Syphon.xcodeproj" -scheme SyphonBridge -configuration Release \
    -derivedDataPath "$WORK/dd" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build > "$WORK/build.log" 2>&1 \
    || { tail -40 "$WORK/build.log"; exit 1; }

STAGE="$WORK/root/Library/Application Support/Syphon/Installer"
mkdir -p "$STAGE"
cp -R "$WORK/dd/Build/Products/Release/SyphonBridge.xpc" "$STAGE/"
BRIDGE="$STAGE/SyphonBridge.xpc"

echo "== Signing the bridge (${APP_IDENTITY:-ad-hoc})"
# Hardened runtime and no entitlements: the bridge must not be sandboxed
if [ -n "${APP_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp ${KEYCHAIN:+--keychain "$KEYCHAIN"} -s "$APP_IDENTITY" "$BRIDGE"
else
    codesign --force --options runtime -s - "$BRIDGE"
fi
codesign --verify --strict "$BRIDGE"
lipo -archs "$BRIDGE/Contents/MacOS/SyphonBridge"

echo "== Building the package"
# Without this the installer may put the bridge wherever it finds another copy of it, such as inside an app
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist" > /dev/null
# (pkgbuild lists no component at all for an XPC service on some versions, which is as good)
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$WORK/components.plist" > /dev/null 2>&1 || true
pkgbuild --root "$WORK/root" --component-plist "$WORK/components.plist" --scripts "$ROOT/Installer/scripts" \
    --identifier "$IDENTIFIER" --version "$VERSION" --install-location / "$WORK/SyphonBridgeAgent.pkg" > /dev/null

# The agent belongs to one user, so the package installs into the home folder and needs no administrator
cat > "$WORK/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Syphon Bridge Agent</title>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="false"/>
    <choices-outline><line choice="default"/></choices-outline>
    <choice id="default"><pkg-ref id="$IDENTIFIER"/></choice>
    <pkg-ref id="$IDENTIFIER" version="$VERSION">SyphonBridgeAgent.pkg</pkg-ref>
</installer-gui-script>
XML
PKG="$OUT/SyphonBridgeAgent-$VERSION.pkg"
rm -f "$PKG"
if [ -n "${INSTALLER_IDENTITY:-}" ]; then
    productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" \
        --sign "$INSTALLER_IDENTITY" --timestamp ${KEYCHAIN:+--keychain "$KEYCHAIN"} "$PKG" > /dev/null
    pkgutil --check-signature "$PKG" | head -3
else
    productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" "$PKG" > /dev/null
    echo "   not signed: Gatekeeper will refuse to open it on other Macs"
fi

if [ -n "${APPLE_ID:-}" ]; then
    echo "== Notarizing"
    xcrun notarytool submit "$PKG" --apple-id "$APPLE_ID" --password "$APPLE_APP_PASSWORD" --team-id "$APPLE_TEAM_ID" --wait \
        | tee "$WORK/notary.log"
    grep -q "status: Accepted" "$WORK/notary.log"
    xcrun stapler staple "$PKG"
fi

echo "== $PKG"

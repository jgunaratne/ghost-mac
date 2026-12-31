#!/usr/bin/env zsh
# Builds GhostMac and its on-device helper, and installs both on a connected iPhone or iPad.
# Usage: DEVELOPMENT_TEAM=ABCDE12345 ./scripts/install-iphone.sh [device-id]
# With no device ID it only builds. Saved Macs and settings are kept.
set -euo pipefail

ROOT="${0:A:h:h}"
TEAM="${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to your Apple developer team ID}"
DEVICE="${1:-}"
OUT="$ROOT/iOS/GhostMac/build"
PRODUCTS="$OUT/Build/Products/Release-iphoneos"
APP="$PRODUCTS/GhostMac.app"
HELPER="$PRODUCTS/GhostMacPhoneAgent-Runner.app"
HELPER_ID="com.ghostmac.phoneagent.xctrunner"

echo "==> Building GhostMac and GhostMac Helper..."
cd "$ROOT/iOS/GhostMac"
xcodegen generate --quiet
rm -rf "$PRODUCTS"
mkdir -p "$OUT"
if ! xcodebuild build-for-testing -project GhostMaciOS.xcodeproj -scheme GhostMacPhoneAgent -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$OUT" -allowProvisioningUpdates \
    DEVELOPMENT_TEAM="$TEAM" ENABLE_TESTABILITY=NO > "$OUT/build.log" 2>&1; then
    grep -E 'error' "$OUT/build.log" | sort -u | head -20
    exit 1
fi

echo "==> Finishing GhostMac Helper..."
# The phone has its own copies of Apple's testing libraries. Bundled ones look for a service that
# no longer exists, and the helper crashes when it opens.
rm -rf "$HELPER/Frameworks"
PLIST="$HELPER/Info.plist"
buddy() { /usr/libexec/PlistBuddy -c "$1" "$PLIST"; }
buddy "Delete :CFBundleDisplayName" 2>/dev/null || true
buddy "Add :CFBundleDisplayName string GhostMac Helper"
buddy "Delete :CFBundleURLTypes" 2>/dev/null || true
buddy "Add :CFBundleURLTypes array"
buddy "Add :CFBundleURLTypes:0 dict"
buddy "Add :CFBundleURLTypes:0:CFBundleURLName string com.ghostmac.helper"
buddy "Add :CFBundleURLTypes:0:CFBundleURLSchemes array"
buddy "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string ghostmac-helper"

ICON_PLIST="$OUT/helper-icon.plist"
xcrun actool "$ROOT/iOS/GhostMac/HelperAssets.xcassets" \
    --compile "$HELPER" \
    --platform iphoneos \
    --minimum-deployment-target 17.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$ICON_PLIST" \
    --target-device iphone --target-device ipad \
    --compress-pngs >/dev/null
buddy "Delete :CFBundleIcons" 2>/dev/null || true
buddy "Delete :CFBundleIcons~ipad" 2>/dev/null || true
buddy "Merge $ICON_PLIST"

# Let the helper read the token and Gemini key that GhostMac shares through the keychain.
ENTITLEMENTS="$OUT/helper.entitlements"
codesign -d --entitlements - --xml "$HELPER" 2>/dev/null > "$ENTITLEMENTS"
PREFIX="$(/usr/libexec/PlistBuddy -c 'Print :application-identifier' "$ENTITLEMENTS")"
PREFIX="${PREFIX%%.*}"
/usr/libexec/PlistBuddy -c 'Delete :keychain-access-groups' "$ENTITLEMENTS" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' \
    -c "Add :keychain-access-groups:0 string $PREFIX.$HELPER_ID" \
    -c "Add :keychain-access-groups:1 string $PREFIX.com.ghostmac.shared" "$ENTITLEMENTS"
IDENTITY="$(codesign -dvv "$HELPER" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
codesign --force --sign "$IDENTITY" --entitlements "$ENTITLEMENTS" "$HELPER"
codesign --verify --deep --strict "$HELPER"
codesign --verify --deep --strict "$APP"
echo "    Signed by $IDENTITY"

if [[ -z "$DEVICE" ]]; then
    echo "==> Built. To install, run this again with a device ID from: xcrun devicectl list devices"
    exit 0
fi

echo "==> Installing..."
xcrun devicectl device install app --device "$DEVICE" "$APP"
xcrun devicectl device install app --device "$DEVICE" "$HELPER"
echo "==> Loading Apple's developer services on the phone (needed once after each restart)..."
xcrun devicectl device info ddiServices --device "$DEVICE" | grep -iE 'usable|compatible' || true
echo "==> Done. Unplug the phone, open GhostMac and choose this device from the menu."

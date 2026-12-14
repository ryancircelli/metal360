#!/usr/bin/env bash
# SPDX-License-Identifier: 0BSD
# Build an unsigned arm64 iOS Payload/Metal360Launcher.app .ipa suitable for
# on-device signing with Feather. No Apple Developer account or signing key used.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCHER_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$LAUNCHER_DIR/ios"
XCODEPROJ="$IOS_DIR/Metal360Launcher.xcodeproj"
ICON_PATH="$IOS_DIR/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

OUT_IPA="${1:-${TMPDIR:-/tmp}/metal360/launcher/Metal360Launcher.ipa}"
BUILD_ROOT="${METAL360_IOS_BUILD_ROOT:-$LAUNCHER_DIR/.build/ios-ipa}"
DERIVED_DATA="$BUILD_ROOT/DerivedData"
STAGE_DIR="$BUILD_ROOT/stage"

if [[ ! -f "$ICON_PATH" ]]; then
    echo "==> Generating procedural 1024x1024 AppIcon.png..."
    python3 "$SCRIPT_DIR/generate_app_icon.py" "$ICON_PATH"
fi

echo "==> Building unsigned Metal360Launcher.app (Release, iphoneos, arm64)..."
rm -rf "$STAGE_DIR"
mkdir -p "$DERIVED_DATA" "$STAGE_DIR/Payload" "$(dirname "$OUT_IPA")"

xcodebuild \
    -project "$XCODEPROJ" \
    -scheme Metal360Launcher \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    ARCHS=arm64 \
    build

APP_BUNDLE="$DERIVED_DATA/Build/Products/Release-iphoneos/Metal360Launcher.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "error: expected built app bundle at $APP_BUNDLE" >&2
    exit 1
fi

echo "==> Staging Payload/Metal360Launcher.app..."
ditto "$APP_BUNDLE" "$STAGE_DIR/Payload/Metal360Launcher.app"
rm -rf "$STAGE_DIR/Payload/Metal360Launcher.app/_CodeSignature"

BIN_PATH="$STAGE_DIR/Payload/Metal360Launcher.app/Metal360Launcher"
PLIST_PATH="$STAGE_DIR/Payload/Metal360Launcher.app/Info.plist"

echo "==> Verifying arm64 Mach-O binary and Info.plist..."
file "$BIN_PATH"
lipo -info "$BIN_PATH"
if ! lipo -info "$BIN_PATH" | grep -q "arm64"; then
    echo "error: binary is not arm64!" >&2
    exit 1
fi
plutil -lint "$PLIST_PATH"

echo "==> Packaging unsigned IPA (zip level 6) -> $OUT_IPA"
rm -f "$OUT_IPA"
(
    cd "$STAGE_DIR"
    zip -6 -r -y "$OUT_IPA" Payload >/dev/null
)

ls -lh "$OUT_IPA"
echo "==> Done: $OUT_IPA"

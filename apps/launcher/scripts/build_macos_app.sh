#!/usr/bin/env bash
# SPDX-License-Identifier: 0BSD
# Build and package a self-contained, ad-hoc signed macOS Metal360.app console
# launcher bundle from the Metal360Launcher Swift package. Zero committed binary
# assets: AppIcon.icns is generated procedurally from generate_app_icon.py via
# sips + iconutil.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCHER_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

OUT_APP="${1:-${METAL360_MACOS_APP_OUT:-${TMPDIR:-/tmp}/metal360/macos-launcher/Metal360.app}}"
BUILD_ROOT="${METAL360_MACOS_BUILD_ROOT:-$LAUNCHER_DIR/.build/macos-app}"
SWIFT_JOBS="${METAL360_SWIFT_JOBS:-4}"
QUIET_MODE="${METAL360_QUIET_MODE:-1}"
APP_VERSION="${METAL360_APP_VERSION:-0.1.0}"
APP_BUILD="${METAL360_APP_BUILD:-1}"

EXECUTABLE_PRODUCT="Metal360LauncherMac"
BUNDLE_EXECUTABLE="Metal360Launcher"
BUNDLE_ID="io.metal360.launcher"
DISPLAY_NAME="Metal360"

run_quiet() {
    if [[ "$QUIET_MODE" != "0" && -x /usr/sbin/taskpolicy ]]; then
        /usr/sbin/taskpolicy -c background "$@"
    else
        "$@"
    fi
}

echo "==> Building $EXECUTABLE_PRODUCT (Release, macOS, jobs=$SWIFT_JOBS, quiet=$QUIET_MODE)..."
run_quiet swift build \
    --package-path "$LAUNCHER_DIR" \
    -c release \
    --product "$EXECUTABLE_PRODUCT" \
    -j "$SWIFT_JOBS"

BIN_DIR="$(swift build --package-path "$LAUNCHER_DIR" -c release --show-bin-path)"
BUILT_BIN="$BIN_DIR/$EXECUTABLE_PRODUCT"
if [[ ! -x "$BUILT_BIN" ]]; then
    echo "error: expected built executable at $BUILT_BIN" >&2
    exit 1
fi

STAGE_DIR="$BUILD_ROOT/stage"
STAGE_APP="$STAGE_DIR/Metal360.app"
CONTENTS_DIR="$STAGE_APP/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
ICON_MASTER_PNG="$BUILD_ROOT/AppIcon-1024.png"
ICONSET_DIR="$BUILD_ROOT/AppIcon.iconset"

echo "==> Generating procedural AppIcon.icns..."
rm -rf "$STAGE_DIR" "$ICONSET_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$ICONSET_DIR" "$(dirname "$OUT_APP")"

run_quiet python3 "$SCRIPT_DIR/generate_app_icon.py" "$ICON_MASTER_PNG"

for spec in \
    "16:icon_16x16.png" \
    "32:icon_16x16@2x.png" \
    "32:icon_32x32.png" \
    "64:icon_32x32@2x.png" \
    "128:icon_128x128.png" \
    "256:icon_128x128@2x.png" \
    "256:icon_256x256.png" \
    "512:icon_256x256@2x.png" \
    "512:icon_512x512.png" \
    "1024:icon_512x512@2x.png"
do
    px="${spec%%:*}"
    name="${spec##*:}"
    if [[ "$px" == "1024" ]]; then
        cp "$ICON_MASTER_PNG" "$ICONSET_DIR/$name"
    else
        sips -z "$px" "$px" "$ICON_MASTER_PNG" --out "$ICONSET_DIR/$name" >/dev/null
    fi
done

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

echo "==> Staging bundle contents..."
cp "$BUILT_BIN" "$MACOS_DIR/$BUNDLE_EXECUTABLE"
chmod 0755 "$MACOS_DIR/$BUNDLE_EXECUTABLE"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

PLIST_PATH="$CONTENTS_DIR/Info.plist"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>${DISPLAY_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${BUNDLE_EXECUTABLE}</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIconName</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${DISPLAY_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${APP_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${APP_BUILD}</string>
	<key>GCSupportedGameControllers</key>
	<array>
		<dict>
			<key>ProfileName</key>
			<string>ExtendedGamepad</string>
		</dict>
		<dict>
			<key>ProfileName</key>
			<string>MicroGamepad</string>
		</dict>
	</array>
	<key>GCSupportsControllerUserInteraction</key>
	<true/>
	<key>GCSupportsGameMode</key>
	<true/>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.games</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSSupportsGameMode</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
EOF

echo "==> Validating Info.plist and Mach-O binary..."
plutil -lint "$PLIST_PATH"
file "$MACOS_DIR/$BUNDLE_EXECUTABLE"
lipo -info "$MACOS_DIR/$BUNDLE_EXECUTABLE"

echo "==> Installing staged bundle to $OUT_APP..."
rm -rf "$OUT_APP"
ditto "$STAGE_APP" "$OUT_APP"

echo "==> Ad-hoc signing and verifying $OUT_APP..."
codesign --force --deep --sign - "$OUT_APP"
codesign --verify --deep --strict --verbose=2 "$OUT_APP"

ls -lh "$OUT_APP/Contents/MacOS/$BUNDLE_EXECUTABLE" "$OUT_APP/Contents/Resources/AppIcon.icns"
echo "==> Done: $OUT_APP"

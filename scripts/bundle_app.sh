#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/Blood Clean.app"
BIN_PATH="$APP_DIR/Contents/MacOS/BloodClean"

echo "==> Building Blood Clean (release, Metal native arm64)..."
cd "$ROOT_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
blood build --release -o "$BIN_PATH"

BUNDLE_ID="${BLOOD_CLEAN_BUNDLE_ID:-dev.bloodclean.app}"

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Blood Clean</string>
    <key>CFBundleExecutable</key>
    <string>BloodClean</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Blood Clean</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.4</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Blood Clean inspects your Desktop folder to measure storage usage and find large or duplicate files.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Blood Clean inspects your Documents folder to measure storage usage and find large or duplicate files.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Blood Clean inspects your Downloads folder to find forgotten installers, large files, and duplicates.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>Blood Clean inspects external folders you choose in Space Lens to calculate storage usage.</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>Blood Clean inspects network folders you explicitly choose in Space Lens to calculate storage usage.</string>
</dict>
</plist>
EOF

# Prefer a local Apple Development identity (or BLOOD_CLEAN_SIGN_ID override) so macOS TCC
# remembers local Full Disk Access and folder grants across rebuilds; fall back to ad-hoc.
SIGN_ID="${BLOOD_CLEAN_SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
fi
if [ -n "$SIGN_ID" ]; then
    echo "==> Local code signing Blood Clean.app with: $SIGN_ID"
    codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
else
    echo "==> Ad-hoc code signing Blood Clean.app..."
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "==> Done! Launch with:"
echo "    open \"$APP_DIR\""

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"

DEV_MODE="${BLOOD_CLEAN_DEV:-0}"
for arg in "$@"; do
    if [ "$arg" = "--dev" ]; then
        DEV_MODE="1"
    fi
done

if [ "$DEV_MODE" = "1" ]; then
    APP_DISPLAY_NAME="Blood Clean Dev"
    EXEC_NAME="BloodCleanDev"
    DEFAULT_BUNDLE_ID="dev.bloodclean.app.dev"
else
    APP_DISPLAY_NAME="Blood Clean"
    EXEC_NAME="BloodClean"
    DEFAULT_BUNDLE_ID="dev.bloodclean.app"
fi

APP_DIR="$DIST_DIR/${APP_DISPLAY_NAME}.app"
BIN_PATH="$APP_DIR/Contents/MacOS/${EXEC_NAME}"

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
    echo "error: Blood Clean requires an Apple Silicon Mac (macOS arm64)." >&2
    exit 1
fi

if ! command -v blood >/dev/null 2>&1; then
    echo "error: 'blood' compiler not found in PATH. Install Blood v0.0.28 first." >&2
    exit 1
fi

echo "==> Building ${APP_DISPLAY_NAME} (release, Metal native arm64)..."
cd "$ROOT_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
blood build --release -o "$BIN_PATH"

ICON_SRC="$ROOT_DIR/assets/AppIcon.icns"
if [ ! -f "$ICON_SRC" ]; then
    echo "==> Generating macOS AppIcon.icns..."
    swift "$ROOT_DIR/scripts/generate_icon.swift" --out "$ICON_SRC"
fi
cp "$ICON_SRC" "$APP_DIR/Contents/Resources/AppIcon.icns"

BUNDLE_ID="${BLOOD_CLEAN_BUNDLE_ID:-$DEFAULT_BUNDLE_ID}"

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_DISPLAY_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${EXEC_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_DISPLAY_NAME}</string>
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

# Signing priority:
# 1. Explicit BLOOD_CLEAN_SIGN_ID ("-" forces ad-hoc signing; "Developer ID Application: ..." enables Hardened Runtime)
# 2. Local "Apple Development:" identity (preserves macOS TCC Full Disk Access grants across local rebuilds)
# 3. Local "Developer ID Application:" identity (enables Hardened Runtime + secure timestamp)
# 4. Ad-hoc signing ("-") when no Apple signing identity is present
SIGN_ID="${BLOOD_CLEAN_SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    SIGN_ID="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Apple Development:/{print $2; exit}')"
    if [ -z "$SIGN_ID" ]; then
        SIGN_ID="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
    fi
fi

if [ -z "$SIGN_ID" ] || [ "$SIGN_ID" = "-" ]; then
    echo "==> Ad-hoc code signing ${APP_DISPLAY_NAME}.app..."
    codesign --force --deep --sign - "$APP_DIR"
elif [[ "$SIGN_ID" == "Developer ID Application:"* ]] || [ "${BLOOD_CLEAN_HARDENED_RUNTIME:-0}" = "1" ]; then
    echo "==> Signing ${APP_DISPLAY_NAME}.app with Hardened Runtime ($SIGN_ID)..."
    if [ "${BLOOD_CLEAN_TIMESTAMP:-auto}" = "none" ]; then
        codesign --force --deep --options runtime --timestamp=none --sign "$SIGN_ID" "$APP_DIR"
    else
        codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$APP_DIR"
    fi
else
    echo "==> Local code signing ${APP_DISPLAY_NAME}.app with: $SIGN_ID"
    codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"

# Refresh Finder and LaunchServices icon caches for the rebuilt bundle.
touch "$APP_DIR"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
    "$LSREG" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "==> Done! Launch with:"
echo "    open \"$APP_DIR\""

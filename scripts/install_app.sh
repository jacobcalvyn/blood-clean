#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Blood Clean.app"
SRC_APP="$ROOT_DIR/dist/$APP_NAME"

TARGET_DIR="/Applications"
MODE="install"
DO_BUILD=1
OPEN_AFTER=0
SIGN_OVERRIDE=""
BUNDLE_ID_OVERRIDE=""

usage() {
    cat << 'EOF'
Install or uninstall Blood Clean directly on macOS (Apple Silicon).

Usage:
  ./scripts/install_app.sh [options]

Options:
  --user              Install to ~/Applications instead of /Applications
  --prefix <dir>      Install into a custom Applications directory
  --sign <identity>   Signing identity ("Developer ID Application: ...",
                      "Apple Development: ...", or "-" for ad-hoc)
  --bundle-id <id>    Override CFBundleIdentifier (default: dev.bloodclean.app)
  --no-build          Reuse existing dist/Blood Clean.app without rebuilding
  --open              Launch Blood Clean after installation
  --uninstall         Remove Blood Clean.app from the target directory
  -h, --help          Show this help message

Environment variables:
  BLOOD_CLEAN_SIGN_ID          Same as --sign
  BLOOD_CLEAN_BUNDLE_ID        Same as --bundle-id
  BLOOD_CLEAN_HARDENED_RUNTIME Set to 1 to force Hardened Runtime on custom certs
  BLOOD_CLEAN_TIMESTAMP        Set to "none" to skip TSA server on offline Dev ID builds

Examples:
  ./scripts/install_app.sh --open
  ./scripts/install_app.sh --user --open
  ./scripts/install_app.sh --sign "Developer ID Application: Your Name (TEAMID)"
  ./scripts/install_app.sh --sign - --user
  ./scripts/install_app.sh --uninstall
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --user)
            TARGET_DIR="$HOME/Applications"
            shift
            ;;
        --prefix)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                echo "error: --prefix requires a directory path." >&2
                exit 1
            fi
            TARGET_DIR="$2"
            shift 2
            ;;
        --sign)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                echo "error: --sign requires a signing identity or '-'." >&2
                exit 1
            fi
            SIGN_OVERRIDE="$2"
            shift 2
            ;;
        --bundle-id)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                echo "error: --bundle-id requires a reverse-DNS identifier." >&2
                exit 1
            fi
            BUNDLE_ID_OVERRIDE="$2"
            shift 2
            ;;
        --no-build)
            DO_BUILD=0
            shift
            ;;
        --open)
            OPEN_AFTER=1
            shift
            ;;
        --uninstall)
            MODE="uninstall"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown option '$1'. Run with --help for usage." >&2
            exit 1
            ;;
    esac
done

# Guard against malformed target prefixes.
if [ "$TARGET_DIR" = "/" ] || [ -z "$TARGET_DIR" ]; then
    echo "error: refusing to install into root directory '/'." >&2
    exit 1
fi
TARGET_DIR="${TARGET_DIR%/}"
TARGET_APP="$TARGET_DIR/$APP_NAME"
TARGET_EXEC="$TARGET_APP/Contents/MacOS/BloodClean"

is_target_running() {
    ps -eo args= | awk -v target="$TARGET_EXEC" '$0 == target || index($0, target " ") == 1 { found=1; exit } END { exit !found }'
}

quit_running_app() {
    if ! is_target_running; then
        return 0
    fi
    echo "==> Closing running $TARGET_APP..."
    osascript -e "tell application \"$TARGET_APP\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 25); do
        if ! is_target_running; then
            return 0
        fi
        sleep 0.2
    done
    echo "error: $TARGET_APP is still running. Quit Blood Clean and run this script again." >&2
    exit 1
}

if [ "$MODE" = "uninstall" ]; then
    if [ ! -e "$TARGET_APP" ]; then
        echo "Blood Clean is not installed at: $TARGET_APP"
        exit 0
    fi
    if [ ! -w "$TARGET_DIR" ]; then
        echo "error: cannot remove $TARGET_APP because $TARGET_DIR is not writable." >&2
        echo "       Re-run with --user (for ~/Applications) or run with elevated permissions." >&2
        exit 1
    fi
    quit_running_app
    rm -rf "$TARGET_APP"
    echo "==> Removed $TARGET_APP"
    exit 0
fi

# Verify host platform and toolchain prerequisites before building.
if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
    echo "error: Blood Clean requires an Apple Silicon Mac (macOS arm64)." >&2
    exit 1
fi

if [ "$DO_BUILD" -eq 1 ]; then
    if ! command -v blood >/dev/null 2>&1; then
        echo "error: 'blood' compiler not found in PATH. Install Blood v0.0.26 first." >&2
        exit 1
    fi
    if ! xcode-select -p >/dev/null 2>&1; then
        echo "error: Xcode Command Line Tools not found. Run: xcode-select --install" >&2
        exit 1
    fi
fi

# Ensure destination directory exists and is writable before starting a build.
if [ ! -d "$TARGET_DIR" ]; then
    if ! mkdir -p "$TARGET_DIR" 2>/dev/null; then
        echo "error: cannot create directory $TARGET_DIR." >&2
        echo "       Try installing for your user only: ./scripts/install_app.sh --user" >&2
        exit 1
    fi
fi
if [ ! -w "$TARGET_DIR" ]; then
    echo "error: $TARGET_DIR is not writable without administrator permissions." >&2
    echo "       Install for your user without sudo: ./scripts/install_app.sh --user" >&2
    exit 1
fi

if [ "$DO_BUILD" -eq 1 ]; then
    if [ -n "$SIGN_OVERRIDE" ]; then
        export BLOOD_CLEAN_SIGN_ID="$SIGN_OVERRIDE"
    fi
    if [ -n "$BUNDLE_ID_OVERRIDE" ]; then
        export BLOOD_CLEAN_BUNDLE_ID="$BUNDLE_ID_OVERRIDE"
    fi
    "$ROOT_DIR/scripts/bundle_app.sh"
fi

if [ ! -d "$SRC_APP" ]; then
    echo "error: built app bundle not found at $SRC_APP. Run without --no-build." >&2
    exit 1
fi

quit_running_app

# Stage into the destination filesystem first, verify codesign, then swap cleanly.
STAGE_APP="$TARGET_DIR/.Blood Clean.app.staging.$$"
BACKUP_APP="$TARGET_DIR/.Blood Clean.app.backup.$$"
cleanup() {
    rm -rf "$STAGE_APP"
    if [ -d "$BACKUP_APP" ] && [ ! -d "$TARGET_APP" ]; then
        mv "$BACKUP_APP" "$TARGET_APP"
    else
        rm -rf "$BACKUP_APP"
    fi
}
trap cleanup EXIT

echo "==> Installing to $TARGET_APP..."
rm -rf "$STAGE_APP" "$BACKUP_APP"
ditto "$SRC_APP" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

if [ -e "$TARGET_APP" ]; then
    mv "$TARGET_APP" "$BACKUP_APP"
fi
mv "$STAGE_APP" "$TARGET_APP"
rm -rf "$BACKUP_APP"

# Refresh Finder, Dock, and Spotlight registration.
touch "$TARGET_APP"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
    "$LSREG" -f "$TARGET_APP" >/dev/null 2>&1 || true
fi

SIGN_INFO="$(codesign -dvv "$TARGET_APP" 2>&1 | awk -F= '/^(Authority|Signature)=/{print $2; exit}' || true)"
echo "==> Installed: $TARGET_APP"
if [ -n "$SIGN_INFO" ]; then
    echo "    Signature: $SIGN_INFO"
fi
echo "    Launch via Spotlight (\"Blood Clean\") or: open \"$TARGET_APP\""

if [ "$OPEN_AFTER" -eq 1 ]; then
    open "$TARGET_APP"
fi

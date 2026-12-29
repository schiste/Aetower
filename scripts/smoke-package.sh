#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/dist/Aetower.app"
APP_BIN="$APP_DIR/Contents/MacOS/Aetower"
APP_PLIST="$APP_DIR/Contents/Info.plist"
APP_ICON="$APP_DIR/Contents/Resources/Aetower.icns"
APP_NOTICES="$APP_DIR/Contents/Resources/THIRD-PARTY-NOTICES.md"
FFI_LIB="$APP_DIR/Contents/Frameworks/libaetower_ffi.dylib"
HELPER_BIN="$APP_DIR/Contents/Helpers/aetower-helper"
MCP_PROXY_BIN="$APP_DIR/Contents/Helpers/aetower-mcp"
CLI_BIN="$APP_DIR/Contents/Helpers/aetower"
UI_RESOURCE_BUNDLE="$APP_DIR/Contents/Resources/AetowerMac_AetowerUI.bundle"
REBUILD=0
LAUNCH=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --rebuild)
            REBUILD=1
            shift
            ;;
        --launch)
            LAUNCH=1
            shift
            ;;
        *)
            echo "unsupported argument: $1" >&2
            exit 1
            ;;
    esac
done

if [ "$REBUILD" -eq 1 ] || [ ! -d "$APP_DIR" ]; then
    # Smoke and its cache validate exactly ROOT/dist. Keep overrides intended
    # for publishing out of the smoke build, including values from .env.
    AETOWER_DIST_DIR="$ROOT/dist" AETOWER_APP_DIR="$APP_DIR" \
        AETOWER_ZIP_PATH="$ROOT/dist/Aetower.zip" AETOWER_RELEASE_ARCHIVE="$ROOT/dist/Aetower.zip" \
        AETOWER_THIRD_PARTY_NOTICES_PATH="$ROOT/dist/THIRD-PARTY-NOTICES.md" \
        sh "$ROOT/scripts/package-macos.sh"
fi

[ -x "$APP_BIN" ]
[ -f "$APP_PLIST" ]
[ -f "$APP_ICON" ]
if [ ! -s "$APP_NOTICES" ] || ! grep -Fxq '# Third-Party Dependency Inventory' "$APP_NOTICES" ||
    ! grep -Fxq '## Upstream license texts' "$APP_NOTICES"; then
    echo "Missing or incomplete bundled third-party notices." >&2
    exit 1
fi
[ -f "$FFI_LIB" ]
[ -x "$MCP_PROXY_BIN" ]
[ -x "$CLI_BIN" ]
[ -d "$UI_RESOURCE_BUNDLE" ]
find "$UI_RESOURCE_BUNDLE" -type f \
    -path '*/Aethyme/agent-contracts/v1/templates/AGENTS.md' -print -quit | grep -q .
# The operator CLI must at least answer --version without a running app; the
# socket-backed verbs are exercised by the live smoke below.
"$CLI_BIN" --version >/dev/null
/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$APP_PLIST" | grep -Fx "Aetower" >/dev/null
/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$APP_PLIST" | grep -Fx "15.0" >/dev/null
# The privileged Endpoint Security helper is optional and excluded by default
# (package-macos.sh only bundles it when AETOWER_INCLUDE_PRIVILEGED_HELPER=1),
# so only assert its presence when it was meant to be included.
if [ "${AETOWER_INCLUDE_PRIVILEGED_HELPER:-0}" = "1" ]; then
    [ -x "$HELPER_BIN" ]
fi

python3 "$ROOT/scripts/relocate-macos-executable.py" --check "$APP_BIN"
codesign --verify --deep --strict "$APP_DIR"

if [ "$LAUNCH" -eq 1 ]; then
    "$APP_BIN" >/tmp/aetower-smoke.log 2>&1 &
    APP_PID=$!
    trap 'kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true' EXIT INT TERM
    sleep 3
    ps -p "$APP_PID" >/dev/null 2>&1
fi

printf '✓ package smoke passed\n'

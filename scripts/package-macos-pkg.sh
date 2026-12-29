#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$ROOT/scripts/check-release-config.py" pkg
DIST_DIR="${AETOWER_DIST_DIR:-$ROOT/dist}"
APP_DIR="${AETOWER_APP_DIR:-$DIST_DIR/Aetower.app}"
PKG_PATH="${AETOWER_PKG_PATH:-$DIST_DIR/Aetower.pkg}"
INSTALLER_IDENTITY="${AETOWER_INSTALLER_SIGN_IDENTITY:-}"
NOTARIZE="${AETOWER_NOTARIZE_PKG:-${AETOWER_NOTARIZE:-1}}"
STAPLE="${AETOWER_STAPLE_PKG:-${AETOWER_STAPLE:-1}}"
NOTARY_PROFILE="${AETOWER_NOTARY_PROFILE:-}"
ALLOW_UNSIGNED="${AETOWER_ALLOW_UNSIGNED_PKG:-0}"

. "$ROOT/scripts/release-bundle-metadata.sh"
read_release_bundle_metadata "$APP_DIR"

if [ -z "$INSTALLER_IDENTITY" ]; then
    INSTALLER_IDENTITY="$(
        security find-identity -v -p basic 2>/dev/null \
            | awk -F'"' '/Developer ID Installer:/ { print $2; exit }'
    )"
fi

if [ -z "$INSTALLER_IDENTITY" ] && [ "$ALLOW_UNSIGNED" != "1" ]; then
    echo "missing Developer ID Installer identity" >&2
    echo "install a Developer ID Installer certificate or set AETOWER_INSTALLER_SIGN_IDENTITY" >&2
    echo "for local-only unsigned testing, set AETOWER_ALLOW_UNSIGNED_PKG=1 AETOWER_NOTARIZE_PKG=0" >&2
    exit 1
fi

BUNDLE_ID="$(release_bundle_value "$APP_DIR" CFBundleIdentifier)"

mkdir -p "$(dirname "$PKG_PATH")"
rm -f "$PKG_PATH"

# Build a distribution pkg (not a bare component archive) so it can carry a
# postinstall script. The script symlinks the bundled `aetower` CLI onto $PATH,
# giving the flagship download the "just works in your shell" experience. The
# app itself offers the same symlink via the in-app "Install Command Line Tool"
# action for DMG/ZIP installs and repair flows; Homebrew uses the cask `binary`
# artifact.
STAGING_ROOT="$(mktemp -d)"
SCRIPTS_DIR="$(mktemp -d)"
COMPONENT_DIR="$(mktemp -d)"
cleanup_pkg() { rm -rf "$STAGING_ROOT" "$SCRIPTS_DIR" "$COMPONENT_DIR"; }
trap cleanup_pkg EXIT

# ditto preserves the app's code signature, symlinks, and xattrs.
ditto "$APP_DIR" "$STAGING_ROOT/$(basename "$APP_DIR")"

cat > "$SCRIPTS_DIR/postinstall" <<'POSTINSTALL'
#!/bin/sh
# Symlink the bundled operator CLI onto PATH. Best-effort: never fail the
# install if /usr/local/bin is unwritable — the user can still run
# `aetower install` or use the in-app action.
CLI="/Applications/Aetower.app/Contents/Helpers/aetower"
BIN="/usr/local/bin"
if [ -x "$CLI" ] && [ ! -L "$BIN" ]; then
    /bin/mkdir -p "$BIN" 2>/dev/null || exit 0
    # Pin the directory before linking. Reject indirect parents even if
    # a symlink appeared between the first check and the directory change.
    cd -P "$BIN" 2>/dev/null || exit 0
    [ "$(pwd -P)" = "$BIN" ] || exit 0
    # Link by basename. An occupied name must fail, even if a directory
    # or a symlink to one appears just before ln runs.
    /bin/ln -s "$CLI" ./ 2>/dev/null || exit 0
fi
exit 0
POSTINSTALL
chmod +x "$SCRIPTS_DIR/postinstall"

COMPONENT_PKG="$COMPONENT_DIR/aetower-app.pkg"
pkgbuild \
    --root "$STAGING_ROOT" \
    --install-location /Applications \
    --scripts "$SCRIPTS_DIR" \
    --identifier "$BUNDLE_ID" \
    --version "$VERSION" \
    "$COMPONENT_PKG"

DIST_XML="$COMPONENT_DIR/distribution.xml"
productbuild --synthesize --package "$COMPONENT_PKG" "$DIST_XML"

if [ -n "$INSTALLER_IDENTITY" ]; then
    productbuild --sign "$INSTALLER_IDENTITY" --distribution "$DIST_XML" \
        --package-path "$COMPONENT_DIR" "$PKG_PATH"
else
    productbuild --distribution "$DIST_XML" \
        --package-path "$COMPONENT_DIR" "$PKG_PATH"
fi

if [ "$NOTARIZE" = "1" ]; then
    if [ -z "$INSTALLER_IDENTITY" ]; then
        echo "AETOWER_NOTARIZE_PKG=1 requires a signed pkg" >&2
        exit 1
    fi
    if [ -z "$NOTARY_PROFILE" ]; then
        echo "AETOWER_NOTARIZE_PKG=1 requires AETOWER_NOTARY_PROFILE" >&2
        exit 1
    fi
    xcrun notarytool submit "$PKG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    if [ "$STAPLE" = "1" ]; then
        xcrun stapler staple "$PKG_PATH"
    fi
fi

printf 'pkg written: %s\n' "$PKG_PATH"
printf 'version: %s build %s\n' "$VERSION" "$BUILD_NUMBER"

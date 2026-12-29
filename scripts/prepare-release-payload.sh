#!/bin/sh
# Assemble the release-payload deployment directory (dist/releases-payload).
#
# Order matters: first sync the live payload down (Pages deploys are full
# snapshots — without the sync, a deploy from a fresh machine would delete
# every historical archive and Sparkle delta), then overlay this release's
# artifacts from dist/.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/release-bundle-metadata.sh"
DIST_DIR="${AETOWER_DIST_DIR:-$ROOT/dist}"
APP_DIR="${AETOWER_APP_DIR:-$DIST_DIR/Aetower.app}"
# The mirror and deploy commands share a separate payload output directory.
OUT="${AETOWER_CLOUDFLARE_RELEASES_DIR:-$ROOT/dist/releases-payload}"
APPCAST_DIR="${AETOWER_APPCAST_DIR:-$DIST_DIR/appcast}"
RELEASE_ARCHIVE="${AETOWER_ZIP_PATH:-${AETOWER_RELEASE_ARCHIVE:-$DIST_DIR/Aetower.zip}}"
THIRD_PARTY_NOTICES="${AETOWER_THIRD_PARTY_NOTICES_PATH:-$DIST_DIR/THIRD-PARTY-NOTICES.md}"
HOMEBREW_CASK="${AETOWER_HOMEBREW_CASK_PATH:-${AETOWER_HOMEBREW_DIR:-$DIST_DIR/homebrew/Casks}/aetower.rb}"
SOURCE_ARCHIVE_DIR="${AETOWER_SOURCE_ARCHIVE_DIR:-$DIST_DIR/source}"
SOURCE_PREFIX="${AETOWER_SOURCE_ARCHIVE_PREFIX:-Aetower}"
# Installers are overlaid onto the site whenever this release actually built
# them (the file exists in dist/). "auto" is the default; set to 1 to require
# them (fail if missing) or 0 to force-exclude and keep the mirrored copy.
DMG_INSTALLER="${AETOWER_DMG_PATH:-$DIST_DIR/Aetower.dmg}"
PKG_INSTALLER="${AETOWER_PKG_PATH:-$DIST_DIR/Aetower.pkg}"
SKIP_SYNC="${AETOWER_SKIP_PAYLOAD_SYNC:-0}"

if [ ! -d "$APPCAST_DIR" ] || [ ! -f "$APPCAST_DIR/appcast.xml" ]; then
    echo "missing appcast artifacts; run sh scripts/release-candidate.sh first" >&2
    exit 1
fi
if [ ! -f "$RELEASE_ARCHIVE" ]; then
    echo "missing release archive: $RELEASE_ARCHIVE" >&2
    exit 1
fi
if [ "${AETOWER_RELEASE_ARCHIVE:-$RELEASE_ARCHIVE}" != "$RELEASE_ARCHIVE" ] &&
    ! cmp -s "$RELEASE_ARCHIVE" "$AETOWER_RELEASE_ARCHIVE"; then
    echo "Matrix ZIP differs from the release payload." >&2
    exit 1
fi
if [ ! -f "$THIRD_PARTY_NOTICES" ]; then
    echo "missing third-party notices: $THIRD_PARTY_NOTICES" >&2
    echo "run sh scripts/generate-third-party-notices.sh first" >&2
    exit 1
fi

selected_installer() {
    if [ "$1" = 0 ]; then return 0; fi
    if [ -f "$2" ]; then
        printf '%s\n' "$2"
    elif [ "$1" = 1 ]; then
        printf 'missing required installer: %s\n' "$2" >&2
        return 1
    else
        printf 'note: no installer at %s, keeping the mirrored copy\n' "$2" >&2
    fi
}

# Verify the bundle before either sync path can replace the existing payload.
DMG="$(selected_installer "${AETOWER_INCLUDE_DMG_IN_SITE:-auto}" "$DMG_INSTALLER")"
PKG="$(selected_installer "${AETOWER_INCLUDE_PKG_IN_SITE:-auto}" "$PKG_INSTALLER")"
read_release_bundle_metadata "$APP_DIR"
if [ "${AETOWER_VERSION:-$VERSION}" != "$VERSION" ] ||
    [ "${AETOWER_BUILD_NUMBER:-$BUILD_NUMBER}" != "$BUILD_NUMBER" ]; then
    echo "The app bundle version or build differs from the selected release." >&2
    exit 1
fi

# Only the current release and its alias may override the live snapshot.
case "$SOURCE_PREFIX" in
    */*|*\\*|*[[:cntrl:]]*) echo "invalid AETOWER_SOURCE_ARCHIVE_PREFIX" >&2; exit 1 ;;
esac
case "$SOURCE_ARCHIVE_DIR" in
    -*) SOURCE_ARCHIVE_DIR="./$SOURCE_ARCHIVE_DIR" ;;
esac
VERSIONED_SOURCE="$SOURCE_ARCHIVE_DIR/$SOURCE_PREFIX-$VERSION-$BUILD_NUMBER-source.tar.gz"
LATEST_SOURCE="$SOURCE_ARCHIVE_DIR/$SOURCE_PREFIX-source.tar.gz"
set -- "$VERSIONED_SOURCE" "$VERSIONED_SOURCE.sha256" "$LATEST_SOURCE" "$LATEST_SOURCE.sha256"
for SOURCE_ARCHIVE in "$@"; do
    if [ -L "$SOURCE_ARCHIVE" ] || [ ! -f "$SOURCE_ARCHIVE" ] || [ ! -s "$SOURCE_ARCHIVE" ]; then
        printf 'missing or invalid source artifact: %s\n' "$SOURCE_ARCHIVE" >&2
        echo "run sh scripts/generate-source-archive.sh first" >&2
        exit 1
    fi
done

# Both the offline and live mirror replace OUT. Check lexical paths and
# symlink destinations so a custom output cannot remove its own inputs.
python3 - "$OUT" "$ROOT/scripts" "$ROOT/infra/releases-pages/_headers" "$APP_DIR" \
    "$APPCAST_DIR" "$SOURCE_ARCHIVE_DIR" "$RELEASE_ARCHIVE" "${AETOWER_RELEASE_ARCHIVE:-}" \
    "$HOMEBREW_CASK" "$THIRD_PARTY_NOTICES" "$DMG_INSTALLER" "$PKG_INSTALLER" <<'PY'
from pathlib import Path
import os
import sys
import unicodedata


def comparison_path(path):
    # Reject aliases on case-insensitive, normalization-insensitive volumes.
    return Path(unicodedata.normalize("NFD", path.casefold()))


for normalize in (os.path.abspath, os.path.realpath):
    output = comparison_path(normalize(sys.argv[1]))
    for path in filter(None, sys.argv[2:]):
        source = comparison_path(normalize(path))
        if source == output or output in source.parents or source in output.parents:
            raise SystemExit("Release payload output overlaps a release input.")
PY

# 1. Sync the currently-published payload (self-healing snapshot base).
if [ "$SKIP_SYNC" = "1" ]; then
    echo "WARNING: skipping live payload sync; the deploy will only contain local artifacts" >&2
    rm -rf "$OUT"
    mkdir -p "$OUT/releases" "$OUT/homebrew/Casks"
    cp "$ROOT/infra/releases-pages/_headers" "$OUT/_headers"
else
    sh "$ROOT/scripts/mirror-live-release-payload.sh"
fi

# 2. Overlay this release's artifacts (newer local files win).
for APPCAST_FILE in "$APPCAST_DIR"/*; do
    [ -f "$APPCAST_FILE" ] || continue
    cp "$APPCAST_FILE" "$OUT/releases/"
done
cp "$RELEASE_ARCHIVE" "$OUT/releases/Aetower.zip"
cp "$THIRD_PARTY_NOTICES" "$OUT/third-party-notices.md"
cp "$@" "$OUT/releases/"
if [ -f "$HOMEBREW_CASK" ]; then
    cp "$HOMEBREW_CASK" "$OUT/homebrew/Casks/aetower.rb"
fi

overlay_installer() {
    if [ -z "$2" ]; then return 0; fi
    cp "$2" "$OUT/releases/Aetower.$1"
    cp "$2" "$OUT/releases/Aetower-$VERSION-$BUILD_NUMBER.$1"
    printf 'overlaid %s: Aetower.%s + Aetower-%s-%s.%s\n' "$1" "$1" "$VERSION" "$BUILD_NUMBER" "$1"
}
overlay_installer dmg "$DMG"
overlay_installer pkg "$PKG"

printf 'prepared release payload: %s\n' "$OUT"
printf 'deploy with: sh scripts/deploy-release-payload.sh\n'

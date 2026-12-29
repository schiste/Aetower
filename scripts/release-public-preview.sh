#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${AETOWER_RELEASE_ENV_FILE:-$ROOT/.env.release.local}"

usage() {
    cat <<EOF
usage: $0 [--prepare-only] [--with-dmg] [--without-dmg] [--with-pkg] [--without-pkg] [--skip-matrix] [--deploy-cloudflare|--publish-cloudflare] [--publish-homebrew-tap] [--skip-public-verify]

Build the public Developer Preview release set:
  1. signed/notarized macOS app + zip
  2. Sparkle appcast and immutable update archive
  3. Homebrew cask artifact
  4. signed/notarized drag-and-drop dmg installer
  5. signed/notarized pkg installer artifact
  6. corresponding source archive
  7. third-party dependency/license inventory
  8. Sparkle distribution matrix verification
  9. Cloudflare Pages static payload
  10. optional Homebrew tap publication

By default this does not publish to Cloudflare. Use --publish-cloudflare only
when the generated release should become visible to Sparkle clients.
Use --publish-homebrew-tap only when the generated cask should be pushed to
the configured Homebrew tap repository.

Use --prepare-only to verify and stage existing release artifacts without
rebuilding, signing or notarizing them.

Public builds include both .dmg and .pkg artifacts by default. Use
--without-dmg or --without-pkg only for local testing and never for a public
download page.
EOF
}

PREPARE_ONLY=0
DEPLOY_CLOUDFLARE=0
WITH_DMG="${AETOWER_RELEASE_WITH_DMG:-}"
WITH_PKG="${AETOWER_RELEASE_WITH_PKG:-}"
RUN_MATRIX=1
VERIFY_PUBLIC=1
PUBLISH_HOMEBREW_TAP="${AETOWER_PUBLISH_HOMEBREW_TAP:-0}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prepare-only)
            PREPARE_ONLY=1
            shift
            ;;
        --with-pkg)
            WITH_PKG=1
            shift
            ;;
        --without-pkg)
            WITH_PKG=0
            shift
            ;;
        --with-dmg)
            WITH_DMG=1
            shift
            ;;
        --without-dmg)
            WITH_DMG=0
            shift
            ;;
        --skip-matrix)
            RUN_MATRIX=0
            shift
            ;;
        --deploy-cloudflare|--publish-cloudflare)
            DEPLOY_CLOUDFLARE=1
            shift
            ;;
        --publish-homebrew-tap)
            PUBLISH_HOMEBREW_TAP=1
            shift
            ;;
        --skip-public-verify)
            VERIFY_PUBLIC=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unsupported argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
else
    echo "release env file not found: $ENV_FILE" >&2
    echo "copy .env.release.example to .env.release.local and fill private values." >&2
    exit 1
fi

CLOUDFLARE_PROJECT="${AETOWER_CLOUDFLARE_PROJECT:-aetower-dev}"
SITE_OUTPUT="${AETOWER_CLOUDFLARE_SITE_DIR:-$ROOT/dist/cloudflare-site}"
WITH_DMG="${WITH_DMG:-${AETOWER_RELEASE_WITH_DMG:-1}}"
WITH_PKG="${WITH_PKG:-${AETOWER_RELEASE_WITH_PKG:-1}}"
case "$WITH_DMG:$WITH_PKG" in
    [01]:[01]) ;;
    *) echo "Release installer selections must be 0 or 1." >&2; exit 1 ;;
esac

if [ "$PREPARE_ONLY" -eq 0 ]; then
    printf '\n=== build signed/notarized macOS release ===\n'
    # Keep the final selection separate from the defaults the candidate reloads.
    AETOWER_PREVIEW_WITH_DMG="$WITH_DMG" \
        AETOWER_PREVIEW_WITH_PKG="$WITH_PKG" \
        sh "$ROOT/scripts/release-candidate.sh"
else
    printf '\n=== prepare-only: reuse existing dist release artifacts ===\n'
fi

# Use the same input paths for validation, matrix checks, and payload staging.
DIST_DIR="${AETOWER_DIST_DIR:-$ROOT/dist}"
APP_DIR="${AETOWER_APP_DIR:-$DIST_DIR/Aetower.app}"
export AETOWER_APPCAST_DIR="${AETOWER_APPCAST_DIR:-$DIST_DIR/appcast}"
export AETOWER_RELEASE_ARCHIVE="${AETOWER_RELEASE_ARCHIVE:-${AETOWER_ZIP_PATH:-$DIST_DIR/Aetower.zip}}"
export AETOWER_ZIP_PATH="${AETOWER_ZIP_PATH:-$AETOWER_RELEASE_ARCHIVE}"
export AETOWER_DMG_PATH="${AETOWER_DMG_PATH:-$DIST_DIR/Aetower.dmg}"
export AETOWER_PKG_PATH="${AETOWER_PKG_PATH:-$DIST_DIR/Aetower.pkg}"
export AETOWER_HOMEBREW_CASK_PATH="${AETOWER_HOMEBREW_CASK_PATH:-${AETOWER_HOMEBREW_DIR:-$DIST_DIR/homebrew/Casks}/aetower.rb}"
export AETOWER_SOURCE_ARCHIVE_DIR="${AETOWER_SOURCE_ARCHIVE_DIR:-$DIST_DIR/source}"
export AETOWER_THIRD_PARTY_NOTICES_PATH="${AETOWER_THIRD_PARTY_NOTICES_PATH:-$DIST_DIR/THIRD-PARTY-NOTICES.md}"
VERSION_BUILD="${AETOWER_VERSION:?missing release version}-${AETOWER_BUILD_NUMBER:?missing release build}"
SOURCE_BASE="$AETOWER_SOURCE_ARCHIVE_DIR/${AETOWER_SOURCE_ARCHIVE_PREFIX:-Aetower}"

require_product() {
    if [ ! -f "$1" ] || [ ! -s "$1" ]; then
        printf 'Missing or empty release artifact: %s\n' "$1" >&2
        exit 1
    fi
}

require_product "$APP_DIR/Contents/Info.plist"
require_product "$AETOWER_RELEASE_ARCHIVE"
require_product "$AETOWER_APPCAST_DIR/appcast.xml"
require_product "$AETOWER_APPCAST_DIR/Aetower-$VERSION_BUILD.zip"
require_product "$AETOWER_HOMEBREW_CASK_PATH"
require_product "$SOURCE_BASE-source.tar.gz"
require_product "$SOURCE_BASE-$VERSION_BUILD-source.tar.gz"
require_product "$AETOWER_THIRD_PARTY_NOTICES_PATH"
BUNDLED_NOTICES="$APP_DIR/Contents/Resources/THIRD-PARTY-NOTICES.md"
require_product "$BUNDLED_NOTICES"
cmp -s "$BUNDLED_NOTICES" "$AETOWER_THIRD_PARTY_NOTICES_PATH" || {
    echo "Release notices differ from the copy in the app." >&2
    exit 1
}

# The published aliases must refer to the exact immutable artifacts. Read only
# the digest from the manifest because its original build directory may differ.
cmp -s "$AETOWER_RELEASE_ARCHIVE" "$AETOWER_APPCAST_DIR/Aetower-$VERSION_BUILD.zip" || {
    echo "Latest ZIP differs from the selected Sparkle archive." >&2
    exit 1
}
if [ "$AETOWER_ZIP_PATH" != "$AETOWER_RELEASE_ARCHIVE" ]; then
    cmp -s "$AETOWER_ZIP_PATH" "$AETOWER_RELEASE_ARCHIVE" || {
        echo "Matrix ZIP differs from the release payload." >&2
        exit 1
    }
fi
cmp -s "$SOURCE_BASE-source.tar.gz" "$SOURCE_BASE-$VERSION_BUILD-source.tar.gz" || {
    echo "Latest source differs from the selected source archive." >&2
    exit 1
}
SOURCE_HASH="$(shasum -a 256 < "$SOURCE_BASE-source.tar.gz")"
for ARCHIVE in "$SOURCE_BASE-source.tar.gz" "$SOURCE_BASE-$VERSION_BUILD-source.tar.gz"; do
    require_product "$ARCHIVE.sha256"
    read -r EXPECTED_HASH _ < "$ARCHIVE.sha256"
    if [ "$EXPECTED_HASH" != "${SOURCE_HASH%% *}" ]; then
        echo "Source checksum mismatch for $ARCHIVE." >&2
        exit 1
    fi
done
if [ "$WITH_DMG" = 1 ]; then require_product "$AETOWER_DMG_PATH"; fi
if [ "$WITH_PKG" = 1 ]; then require_product "$AETOWER_PKG_PATH"; fi

if [ "$RUN_MATRIX" -eq 1 ]; then
    printf '\n=== verify Sparkle distribution matrix ===\n'
    set --
    if [ "$WITH_DMG" -eq 1 ]; then
        set -- "$@" --require-dmg
    fi
    if [ "$WITH_PKG" -eq 1 ]; then
        set -- "$@" --require-pkg
    fi
    sh "$ROOT/scripts/verify-sparkle-distribution-matrix.sh" "$@"
fi

printf '\n=== prepare release payload (synced with live history) ===\n'
AETOWER_INCLUDE_DMG_IN_SITE="$WITH_DMG" \
    AETOWER_INCLUDE_PKG_IN_SITE="$WITH_PKG" \
    sh "$ROOT/scripts/prepare-release-payload.sh"

printf '\n=== prepare Cloudflare Pages website ===\n'
sh "$ROOT/scripts/prepare-cloudflare-site.sh"

printf '\n=== public preview release set ready ===\n'
printf '  macOS app:       %s\n' "$APP_DIR"
printf '  sparkle zip:     %s\n' "$AETOWER_RELEASE_ARCHIVE"
if [ "$WITH_DMG" -eq 1 ]; then
    printf '  dmg installer:   %s\n' "$AETOWER_DMG_PATH"
fi
if [ "$WITH_PKG" -eq 1 ]; then
    printf '  pkg installer:   %s\n' "$AETOWER_PKG_PATH"
fi
printf '  appcast dir:     %s\n' "$AETOWER_APPCAST_DIR"
printf '  homebrew cask:   %s\n' "$AETOWER_HOMEBREW_CASK_PATH"
printf '  source archive:  %s\n' "$SOURCE_BASE-$VERSION_BUILD-source.tar.gz"
printf '  notices:         %s\n' "$AETOWER_THIRD_PARTY_NOTICES_PATH"
printf '  release payload: %s\n' "${AETOWER_CLOUDFLARE_RELEASES_DIR:-$ROOT/dist/releases-payload}"
printf '  cloudflare site: %s\n' "$SITE_OUTPUT"

if [ "$DEPLOY_CLOUDFLARE" -eq 1 ]; then
    printf '\n=== publish release payload (aetower-releases) ===\n'
    printf 'Publishing updates the configured appcast and makes this build discoverable by Sparkle clients.\n'
    sh "$ROOT/scripts/deploy-release-payload.sh"
    if [ "$VERIFY_PUBLIC" -eq 1 ]; then
        printf '\n=== verify published release ===\n'
        AETOWER_VERIFY_DMG="$WITH_DMG" \
            AETOWER_VERIFY_PKG="$WITH_PKG" \
            sh "$ROOT/scripts/verify-published-release.sh"
    else
        printf '\nPublished release verification skipped by --skip-public-verify.\n'
    fi
    printf '\n=== publish website (%s) ===\n' "$CLOUDFLARE_PROJECT"
    sh "$ROOT/scripts/deploy-website.sh"
else
    printf '\nCloudflare publish intentionally skipped.\n'
    printf 'Publish explicitly with:\n'
    printf '  sh scripts/release-public-preview.sh --prepare-only --publish-cloudflare --publish-homebrew-tap\n'
    printf 'Website-only changes deploy with:\n'
    printf '  sh scripts/deploy-website.sh\n'
fi

if [ "$PUBLISH_HOMEBREW_TAP" -eq 1 ]; then
    printf '\n=== publish Homebrew tap ===\n'
    if [ "$DEPLOY_CLOUDFLARE" -eq 0 ]; then
        printf 'Cloudflare publish was skipped; assuming the cask URL is already public.\n'
    fi
    sh "$ROOT/scripts/publish-homebrew-tap.sh"
else
    printf '\nHomebrew tap publish intentionally skipped.\n'
    printf 'Publish explicitly with:\n'
    printf '  sh scripts/release-public-preview.sh --prepare-only --publish-homebrew-tap\n'
fi

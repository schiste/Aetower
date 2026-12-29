#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${AETOWER_RELEASE_ENV_FILE:-$ROOT/.env.release.local}"

if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

VERSION="${AETOWER_VERSION:-}"
BUILD_NUMBER="${AETOWER_BUILD_NUMBER:-}"
DIST_DIR="${AETOWER_DIST_DIR:-$ROOT/dist}"
OUTPUT_DIR="${AETOWER_SOURCE_ARCHIVE_DIR:-$DIST_DIR/source}"
ARCHIVE_PREFIX="${AETOWER_SOURCE_ARCHIVE_PREFIX:-Aetower}"

if [ -z "$VERSION" ]; then
    echo "AETOWER_VERSION is required to generate a source archive" >&2
    exit 1
fi
if [ -z "$BUILD_NUMBER" ]; then
    echo "AETOWER_BUILD_NUMBER is required to generate a source archive" >&2
    exit 1
fi
case "$VERSION" in
    [!0-9A-Za-z]*|*[!0-9A-Za-z._-]*) echo "invalid AETOWER_VERSION" >&2; exit 1 ;;
esac
case "$BUILD_NUMBER" in
    .*|*.|*..*|*[!0-9.]*) echo "invalid AETOWER_BUILD_NUMBER" >&2; exit 1 ;;
esac
case "$ARCHIVE_PREFIX" in
    */*|*\\*|*[[:cntrl:]]*) echo "invalid AETOWER_SOURCE_ARCHIVE_PREFIX" >&2; exit 1 ;;
esac
case "$OUTPUT_DIR" in
    -*) OUTPUT_DIR="./$OUTPUT_DIR" ;;
esac
if ! git -C "$ROOT" diff --quiet || ! git -C "$ROOT" diff --cached --quiet; then
    echo "refusing to generate a release source archive from a dirty worktree" >&2
    echo "commit or stash tracked changes so source matches the released binary" >&2
    exit 1
fi

COMMIT_SHA="$(git -C "$ROOT" rev-parse --verify HEAD)"
VERSIONED_NAME="$ARCHIVE_PREFIX-$VERSION-$BUILD_NUMBER-source.tar.gz"
LATEST_NAME="$ARCHIVE_PREFIX-source.tar.gz"
VERSIONED_PATH="$OUTPUT_DIR/$VERSIONED_NAME"
LATEST_PATH="$OUTPUT_DIR/$LATEST_NAME"

set -- "$VERSIONED_NAME" "$VERSIONED_NAME.sha256" "$LATEST_NAME" "$LATEST_NAME.sha256"
mkdir -p "$OUTPUT_DIR"
for NAME in "$@"; do
    DEST="$OUTPUT_DIR/$NAME"
    if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -f "$DEST" ]; }; then
        printf 'refusing to replace non-regular source artifact: %s\n' "$DEST" >&2
        exit 1
    fi
done

# Stage on the destination filesystem. Each rename replaces only its own
# artifact, and a failed producer leaves all previous artifacts untouched.
STAGE="$(mktemp -d "$OUTPUT_DIR/.aetower-source.XXXXXXXX")"
cleanup() {
    rm -f "$STAGE/source.tar"
    for NAME in "$@"; do rm -f "$STAGE/$NAME"; done
    rmdir "$STAGE"
}
trap 'cleanup "$@"' EXIT
trap 'exit 1' HUP INT TERM

# Keep producer exit statuses separate under POSIX sh.
git -C "$ROOT" archive \
    --format=tar \
    --prefix="$ARCHIVE_PREFIX-$VERSION-$BUILD_NUMBER-source/" \
    "$COMMIT_SHA" > "$STAGE/source.tar"
gzip -n < "$STAGE/source.tar" > "$STAGE/$VERSIONED_NAME"
cp "$STAGE/$VERSIONED_NAME" "$STAGE/$LATEST_NAME"
HASH="$(shasum -a 256 < "$STAGE/$VERSIONED_NAME")"
for NAME in "$VERSIONED_NAME" "$LATEST_NAME"; do
    printf '%s  %s\n' "${HASH%% *}" "$NAME" > "$STAGE/$NAME.sha256"
done

for NAME in "$@"; do
    mv -f "$STAGE/$NAME" "$OUTPUT_DIR/$NAME"
done

printf 'source archive: %s\n' "$VERSIONED_PATH"
printf 'source archive latest alias: %s\n' "$LATEST_PATH"

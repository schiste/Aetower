#!/bin/sh
# Source from the installer, cask and payload scripts. The built app owns
# the published version, even if the build environment has since changed.
release_bundle_value() {
    if ! value="$(/usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist")"; then
        printf 'could not read %s from %s/Contents/Info.plist\n' "$2" "$1" >&2
        return 1
    fi
    case "$value" in
        *[![:space:]]*) printf '%s\n' "$value" ;;
        *) printf 'empty %s in %s/Contents/Info.plist\n' "$2" "$1" >&2; return 1 ;;
    esac
}

read_release_bundle_metadata() {
    if [ ! -d "$1" ]; then
        printf 'missing app bundle: %s\n' "$1" >&2
        echo "run sh scripts/release-candidate.sh first" >&2
        return 1
    fi
    if [ ! -f "$1/Contents/Info.plist" ]; then
        printf 'missing bundle metadata: %s/Contents/Info.plist\n' "$1" >&2
        return 1
    fi

    # Match the release-preflight rules before interpolating archive names.
    VERSION="$(release_bundle_value "$1" CFBundleShortVersionString)" || return 1
    case "$VERSION" in
        [!0-9A-Za-z]*|*[!0-9A-Za-z._-]*)
            echo "invalid CFBundleShortVersionString in app bundle" >&2
            return 1 ;;
    esac
    BUILD_NUMBER="$(release_bundle_value "$1" CFBundleVersion)" || return 1
    case "$BUILD_NUMBER" in
        .*|*.|*..*|*[!0-9.]*)
            echo "invalid CFBundleVersion in app bundle" >&2
            return 1 ;;
    esac
}

#!/bin/sh
# Read the two literal stanzas emitted by generate-homebrew-cask.sh. The
# mirror builds an archive path from the result, so apply release-preflight's
# version and build grammar before exposing either value.
read_cask_metadata() {
    CASK_VERSION=
    CASK_SHA256=
    if ! cask_pair="$(LC_ALL=C awk -F '"' '
        /^[[:space:]]*(version|sha256)([^[:alnum:]_]|$)/ {
            if (NF != 3 || $3 !~ /^[[:space:]]*$/) invalid = 1
            if ($1 ~ /^[[:space:]]*version[[:space:]]+$/) {
                versions++
                version = $2
            } else if ($1 ~ /^[[:space:]]*sha256[[:space:]]+$/) {
                hashes++
                digest = $2
            } else {
                invalid = 1
            }
        }
        END {
            if (invalid || versions != 1 || hashes != 1 ||
                version !~ /^[0-9A-Za-z][0-9A-Za-z._-]*,[0-9]+([.][0-9]+)*$/ ||
                length(digest) != 64 || digest !~ /^[0-9a-f]+$/) exit 1
            print version, digest
        }
    ' < "$1")"; then
        printf 'invalid Homebrew cask metadata: %s\n' "$1" >&2
        return 1
    fi
    # Both output variables are used by the sourcing scripts.
    # shellcheck disable=SC2034
    IFS=' ' read -r CASK_VERSION CASK_SHA256 <<EOF
$cask_pair
EOF
}

#!/bin/sh
# Sourced by release wrappers after setting ROOT. The release environment is
# trusted local shell configuration. Do not source downloaded metadata.
ENV_FILE="${AETOWER_RELEASE_ENV_FILE:-$ROOT/.env.release.local}"

source_release_environment() {
    # POSIX dot searches PATH for a bare name. Anchor it to the directory
    # where the caller tested for the file.
    case "$ENV_FILE" in
        */*)
            # shellcheck disable=SC1090
            . "$ENV_FILE"
            ;;
        *)
            # shellcheck disable=SC1090
            . "./$ENV_FILE"
            ;;
    esac
}

load_release_environment() {
    [ -f "$ENV_FILE" ] || return 0
    case "$-" in
        *a*) source_release_environment "$@" ;;
        *)
            set -a
            source_release_environment "$@"
            set +a
            ;;
    esac
}

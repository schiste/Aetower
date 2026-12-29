#!/bin/sh
# Shared limits for Rust and Swift builds. Source after setting ROOT.
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || printf '%s' cargo)}"
if [ -n "${HOME:-}" ] && [ -x "$HOME/.cargo/bin/cargo" ] \
    && [ "$CARGO_BIN" = "$HOME/.chau7/cto_bin/cargo" ]; then
    CARGO_BIN="$HOME/.cargo/bin/cargo"
fi

if [ -z "${AETOWER_BUILD_JOBS:-}" ]; then
    build_cpus="$(sysctl -n hw.ncpu 2>/dev/null || printf '2')"
    build_memory="$(sysctl -n hw.memsize 2>/dev/null || printf '17179869184')"
    # Leave CPU headroom and budget 8 GiB of host RAM per compiler job.
    # This limits concurrency; it is not a hard process memory limit.
    AETOWER_BUILD_JOBS=$((build_cpus / 2))
    build_memory_jobs=$((build_memory / 8589934592))
    [ "$AETOWER_BUILD_JOBS" -le "$build_memory_jobs" ] || AETOWER_BUILD_JOBS="$build_memory_jobs"
    [ "$AETOWER_BUILD_JOBS" -le 4 ] || AETOWER_BUILD_JOBS=4
    [ "$AETOWER_BUILD_JOBS" -ge 1 ] || AETOWER_BUILD_JOBS=1
fi
case "$AETOWER_BUILD_JOBS" in
    ''|*[!0-9]*) echo "AETOWER_BUILD_JOBS must be a positive integer" >&2; exit 2 ;;
esac
if ! [ "$AETOWER_BUILD_JOBS" -gt 0 ] 2>/dev/null; then
    echo "AETOWER_BUILD_JOBS must be a positive integer" >&2
    exit 2
fi
CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$AETOWER_BUILD_JOBS}"
export CARGO_BUILD_JOBS AETOWER_BUILD_JOBS

# Use a subshell so retry counters and paths cannot overwrite caller state.
remove_tree() (
    target_path="$1"
    attempts="${2:-5}"
    sleep_seconds="${3:-1}"
    while [ "${target_path%/}" != "$target_path" ]; do
        target_path="${target_path%/}"
    done
    case "$target_path" in
        ""|.|..|*/.|*/..)
            printf 'unsafe cleanup path: %s\n' "$1" >&2
            return 1 ;;
    esac
    attempt=1
    while [ "$attempt" -le "$attempts" ]; do
        if [ ! -e "$target_path" ] && [ ! -L "$target_path" ]; then
            return 0
        fi
        if ! rm -rf -- "$target_path"; then
            printf 'could not remove %s on attempt %s\n' "$target_path" "$attempt" >&2
        fi
        if [ ! -e "$target_path" ] && [ ! -L "$target_path" ]; then
            return 0
        fi
        if [ "$attempt" -lt "$attempts" ]; then
            sleep "$sleep_seconds"
        fi
        attempt=$((attempt + 1))
    done
    printf 'failed to remove %s after %s attempt(s)\n' "$target_path" "$attempts" >&2
    return 1
)

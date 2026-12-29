#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/build-settings.sh"

# Run after build-rust.sh. Keep instrumentation out of the usual SwiftPM cache.
coverage_test() {
    swift test --package-path "$ROOT/macos" --scratch-path "$ROOT/tmp/swift-coverage" \
        -j "$AETOWER_BUILD_JOBS" "$@"
}

coverage_test --enable-code-coverage
report=$(coverage_test --show-codecov-path)
python3 "$ROOT/scripts/report-swift-coverage.py" "$report"

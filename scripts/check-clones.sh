#!/bin/bash
set -euo pipefail

# Keep existing duplicates from masking new copies. A second pass limits
# duplication within the additions themselves to two percent.
base=${1:-HEAD}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
check_clones() {
    local format=$1 source=$2 suffix=$3
    jscpd --silent --format "$format" --min-tokens 60 \
        --baseline "scripts/$format-clones.json" --fail-on-new-clones=0 "$source"
    git diff --no-ext-diff --unified=0 "$base" -- "$source/*.$suffix" |
        awk '/^\+\+\+ / {next} /^\+/ {print substr($0,2)}' > "$scratch/added.$suffix"
    if [[ -s "$scratch/added.$suffix" ]]; then
        jscpd --silent --format "$format" --min-tokens 60 --threshold 2 "$scratch/added.$suffix"
    fi
}
check_clones rust rust/crates rs
check_clones swift macos/Sources/AetowerUI swift

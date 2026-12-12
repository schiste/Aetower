#!/bin/bash
set -euo pipefail

# Check additions first, then compare full sources against the base.
base=${1:-HEAD}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
check_additions() {
    local format=$1 source=$2 suffix=$3
    git diff --no-ext-diff --unified=0 "$base" -- "$source/*.$suffix" |
        awk '/^\+\+\+ / {next} /^\+/ {print substr($0,2)}' > "$scratch/added.$suffix"
    if [[ -s "$scratch/added.$suffix" ]]; then
        jscpd --silent --format "$format" --min-tokens 60 --threshold 2 "$scratch/added.$suffix"
    fi
}

# Reject copies inside the patch before preparing the full comparison.
check_additions rust rust/crates rs
check_additions swift macos/Sources/AetowerUI swift

# Generate fingerprints with the same tokenizer and relative paths on both sides.
check_clones() {
    local format=$1 source=$2 suffix=$3
    [[ -s "$scratch/added.$suffix" ]] || return 0
    git archive "$base" -- "$source" | tar -xf - -C "$scratch"
    (
        cd "$scratch"
        jscpd --silent --format "$format" --min-tokens 60 \
            --baseline "$format-clones.json" --update-baseline "$source"
    )
    jscpd --silent --format "$format" --min-tokens 60 \
        --baseline "$scratch/$format-clones.json" --fail-on-new-clones=0 "$source"
}
check_clones rust rust/crates rs
check_clones swift macos/Sources/AetowerUI swift

#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/build-settings.sh"
deny_bin="$(command -v cargo-deny || true)"
if [ -z "$deny_bin" ]; then
    echo "missing required tool: cargo-deny (install with: cargo install cargo-deny --locked)" >&2
    exit 1
fi
cd "$ROOT/rust"
# Keep the RUSTSEC-2026-0374 exception confined to the Swift generator.
runtime_tree=$("$CARGO_BIN" tree --locked --workspace --exclude uniffi-bindgen-swift --edges normal,build --prefix none)
if printf '%s\n' "$runtime_tree" | grep -q '^basic-toml '; then
    echo "basic-toml is allowed only in uniffi-bindgen-swift" >&2
    exit 1
fi
CARGO="$CARGO_BIN" "$deny_bin" check advisories bans sources \
    --disable-fetch --config "$ROOT/deny.toml"

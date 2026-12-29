#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/build-settings.sh"

# Optional second opinion for full local runs. Keep each reviewed exception
# as one argument without interpreting policy data as shell syntax.
if [ "$#" -eq 1 ] && [ "$1" = "--audit" ]; then
    exec python3 - "$CARGO_BIN" "$ROOT" <<'PY'
import os
from pathlib import Path
import re
import sys
import tomllib

cargo, root = sys.argv[1], Path(sys.argv[2])
try:
    with (root / "deny.toml").open("rb") as policy:
        advisories = tomllib.load(policy).get("advisories")
except (OSError, ValueError) as error:
    raise SystemExit(f"Cannot read deny.toml: {error}") from error

if not isinstance(advisories, dict) or not isinstance(advisories.get("ignore", []), list):
    raise SystemExit("Invalid advisory policy in deny.toml")
args = [cargo, "audit", "--file", str(root / "rust/Cargo.lock")]
for entry in advisories.get("ignore", []):
    if not isinstance(entry, dict):
        raise SystemExit("Every ignored advisory in deny.toml needs an ID and a reason")
    advisory, reason = entry.get("id"), entry.get("reason")
    if not isinstance(advisory, str) or not re.fullmatch(r"RUSTSEC-[0-9]{4}-[0-9]{4}", advisory):
        raise SystemExit("Invalid RustSec advisory ID in deny.toml")
    if not isinstance(reason, str) or not reason.strip():
        raise SystemExit(f"Missing reason for {advisory} in deny.toml")
    args.extend(["--ignore", advisory])
os.execvp(cargo, args)
PY
fi
if [ "$#" -ne 0 ]; then
    echo "usage: check-dependencies.sh [--audit]" >&2
    exit 2
fi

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

#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Test the repository's Rust toolchain without asking rustup to install it.
export RUSTUP_AUTO_INSTALL=0
rust_version=$(sed -n 's/^channel = "\([^"]*\)"/\1/p' rust-toolchain.toml)
deny_version=$(sed -n 's/^ *CARGO_DENY_VERSION: "\([^"]*\)"/\1/p' .github/workflows/quality.yml)
rust_hint="rustup toolchain install $rust_version --profile minimal --component rustfmt --component clippy"
deny_hint="cargo install cargo-deny --version $deny_version --locked"
xcode_hint="Select Xcode with Swift 6 and the macOS 15 SDK or newer in Settings > Locations"

missing=0
check_tool() {
    name=$1
    install_hint=$2
    shift 2
    if ! actual=$("$@" 2>/dev/null); then
        missing=1
        printf '  ✗ %-12s %s\n' "$name" "$install_hint"
    elif { [ "$name" = cargo-deny ] && [ "$actual" != "cargo-deny $deny_version" ]; } ||
         { [ "$name" = rustc ] && [ "${actual%% (*}" != "rustc $rust_version" ]; }; then
        printf '  ! %-12s To match CI, run %s\n' "$name" "$install_hint"
    else
        printf '  ✓ %s\n' "$name"
    fi
}

check_xcode() {
    sdk=$(xcrun --sdk macosx --show-sdk-version) || return 1
    [ "${sdk%%.*}" -ge 15 ] || return 1
    compiler=$(xcrun swift --version) || return 1
    compiler=${compiler#*Swift version }
    [ "${compiler%%.*}" -ge 6 ]
}

printf '\nGate toolchain:\n'
check_tool git "brew install git" git --version
check_tool xcrun "$xcode_hint" check_xcode
check_tool swift "$xcode_hint" command -v swift
check_tool swiftc "$xcode_hint" command -v swiftc
check_tool rustc "$rust_hint" rustc --version
check_tool cargo "$rust_hint" cargo --version
check_tool rustfmt "$rust_hint" cargo fmt --version
check_tool clippy "$rust_hint" cargo clippy --version
check_tool cargo-deny "$deny_hint" cargo-deny --version
check_tool python3 "brew install python (use Python 3.11+)" python3 -c 'import tomllib'
check_tool node "brew install node" node -e 'void [Headers, Request, Response, ReadableStream, AbortController]'
check_tool rg "brew install ripgrep" command -v rg
for tool in swiftlint semgrep shellcheck gitleaks jq; do
    check_tool "$tool" "brew install $tool" command -v "$tool"
done

if [ "$missing" -ne 0 ]; then
    printf '\nHooks unchanged. See CONTRIBUTING.md for setup, then rerun sh scripts/install-hooks.sh.\n'
    exit 1
fi

chmod +x \
    "$ROOT/scripts/ci-local.sh" \
    "$ROOT/scripts/install-hooks.sh" \
    "$ROOT/scripts/smoke-package.sh" \
    "$ROOT/.githooks/pre-commit" \
    "$ROOT/.githooks/pre-push"
git -C "$ROOT" config core.hooksPath .githooks
printf '\n✓ git hooks installed (.githooks)\n'

if [ ! -f "$ROOT/rust/target/debug/libaetower_ffi.dylib" ]; then
    printf '\nBuild the Rust bridge before running Swift tests.\n'
    printf '  sh scripts/build-rust.sh\n\n'
fi

#!/bin/sh
# The Intel image lacks bottles for current quality tools. Never compile them in CI.
set -eu

root=$(mktemp -d "$RUNNER_TEMP/aetower-tools.XXXXXX")
bin="$root/bin"
mkdir "$bin"

fetch() {
    curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' "$1" -o "$root/$2"
    printf '%s  %s\n' "$3" "$root/$2" | shasum -a 256 -c -
}

test "$CARGO_DENY_VERSION" = 0.19.0
fetch https://github.com/EmbarkStudios/cargo-deny/releases/download/0.19.0/cargo-deny-0.19.0-x86_64-apple-darwin.tar.gz deny.tgz \
    c42163655413f7e872638cd8c4345a327b512ef0ab99109e9cced691b95af5fb
tar -xzf "$root/deny.tgz" -C "$bin" --strip-components=1 cargo-deny-0.19.0-x86_64-apple-darwin/cargo-deny

fetch https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_darwin_x64.tar.gz leaks.tgz \
    dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709
tar -xzf "$root/leaks.tgz" -C "$bin" gitleaks

fetch https://github.com/koalaman/shellcheck/releases/download/v0.11.0/shellcheck-v0.11.0.darwin.x86_64.tar.gz shell.tgz \
    c2c15e08df0e8fbc374c335b230a7ee958c313fa5714817a59aa59f1aa594f51
tar -xzf "$root/shell.tgz" -C "$bin" --strip-components=1 shellcheck-v0.11.0/shellcheck

fetch https://github.com/realm/SwiftLint/releases/download/0.65.1/portable_swiftlint.zip swift.zip \
    c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0
unzip -q "$root/swift.zip" swiftlint -d "$bin"

# Expose only the scanner, leaving the runner's default Python untouched.
set -- "$RUNNER_TOOL_CACHE"/Python/3.12.*/x64/bin/python3.12
"$1" -m venv "$root/env"
"$root/env/bin/python" -m pip install --only-binary=:all: --require-hashes -r scripts/semgrep-intel.txt
cat > "$bin/semgrep" <<'EOF'
#!/bin/sh
tools="$(dirname "$0")/../env/bin"
export PATH="$tools:$PATH"
exec "$tools/semgrep" "$@"
EOF
chmod +x "$bin/semgrep"
export SEMGREP_SEND_METRICS=off SEMGREP_ENABLE_VERSION_CHECK=0
for tool in cargo-deny gitleaks shellcheck swiftlint semgrep; do
    "$bin/$tool" --version
done
printf '%s\n' "$bin" >> "$GITHUB_PATH"

# Contributing to Aetower

## Set up a checkout

Use macOS 15 or newer with Git and Xcode. Select the command line tools in
**Xcode → Settings → Locations**. The Swift package needs Swift 6 and the
macOS 15 SDK or newer. From the repository root, check the selected tools.

```sh
xcrun --sdk macosx --show-sdk-version
xcrun swift --version
```

Install [rustup](https://rustup.rs/) and put its tools on your `PATH`.
The following commands use Homebrew for the other tools. The Rust version
and components follow [rust-toolchain.toml](rust-toolchain.toml). The
dependency checker matches the [quality workflow](.github/workflows/quality.yml).

```sh
rustup toolchain install 1.92.0 --profile minimal --component rustfmt --component clippy
cargo install cargo-deny --version 0.19.0 --locked
brew install python node ripgrep jq gitleaks swiftlint semgrep shellcheck
```

Use Python 3.11 or newer for `tomllib`. The Python suite also runs the
release router tests in Node.js. Use a current Node.js LTS with Fetch and
Web Streams enabled. The separate [pull request duplication check](.github/workflows/clones.yml)
installs its own locked copy of `jscpd` with npm.

Fetch the advisory database before your first pre-push run and refresh it
periodically. The dependency check uses the local database with fetching
disabled. The installer checks the tools before changing permissions and
setting this checkout's Git `core.hooksPath` to `.githooks`.

```sh
(cd rust && cargo deny fetch db --config ../deny.toml)
sh scripts/install-hooks.sh
```

## Run tests

Choose the suite for your change. The Rust wrapper runs the workspace and
the Swift binding generator separately. Keep the MCP and helper tests
serial even when running just one crate. The MCP storage tests share
process-wide state.

```sh
sh scripts/test-rust-workspace.sh
cargo test --locked --manifest-path rust/Cargo.toml -p aetower-mcp -- --test-threads=1
cargo test --locked --manifest-path rust/Cargo.toml -p aetower-helper -- --test-threads=1
```

Build the Rust bridge before testing the Swift package. Repeat the build
when the bridge changes and include updated generated bindings in your
change.

```sh
sh scripts/build-rust.sh
/usr/bin/swift test --package-path macos --scratch-path "$PWD/macos/.build"
```

Run the script suite or just the offline release router tests.

```sh
python3 -B -m unittest discover -s scripts/tests -v
node scripts/tests/test_release_router.mjs
```

## Before opening a pull request

The pre-commit hook checks staged changes. The pre-push hook runs the
broader suite, including dependency checks, linting, Rust and Swift tests,
binding freshness, benchmarks and package smoke tests. To run either gate
yourself, use the matching command.

```sh
sh scripts/ci-local.sh --mode pre-commit
sh scripts/ci-local.sh --mode pre-push
```

See [Local CI](docs/local-ci.md) for extended checks and troubleshooting.
Describe the problem, your change and the tests you ran in the pull
request. Report vulnerabilities through [Security](SECURITY.md).

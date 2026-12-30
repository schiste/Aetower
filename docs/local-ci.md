---
type: how-to
status: active
review_cycle: 180
last_reviewed: 2026-12-29
---

# Pre-commit and Pre-push Quality Gates

Aetower's Git hooks in `.githooks/` call `scripts/ci-local.sh`. Pick the mode
that matches the scope of your change.

- `pre-commit` protects the staged file set before the commit is created.
- `pre-push` protects the full local integration surface before work leaves the
  machine.
- `full` adds packaged-app operator/MCP smoke and optional `cargo-audit`
  cross-checking.

### Hosted checks

Each PR runs [one Ubuntu job](../.github/workflows/clones.yml) for dependency
policy tests, source checks, reachability, layer boundaries and duplication.
New commits cancel superseded jobs on that PR. Merging does not start a Mac.

Run the [macOS 15 gate](../.github/workflows/quality.yml) once for an integrated
batch before release. Supply the full SHA of the preceding verified revision.
For example, with that SHA in `BASE`, run the following from the checkout.

```sh
gh workflow run quality.yml --ref master -f diff_base="$BASE"
```

Check the run's head SHA against the intended revision. A passing PR job
does not establish native compatibility. The workflow rejects non-ancestors
and an empty range. Release tags also run the suite automatically, using the
previous first-parent tag or the first commit as the comparison base.

The gate scans the complete batch with the quality guard and Gitleaks,
refreshes the advisories even on a cache hit, runs the dependency policy
before restoring compiler outputs and runs the unfiltered pre-push suite.
Actions use pinned SHAs. Cache keys include toolchains, SDKs and source inputs.

## Installation

Follow [the contributor setup guide](../CONTRIBUTING.md) to install the
toolchain. From the repository root, install the hooks and fetch the initial
advisory database.

```sh
sh scripts/install-hooks.sh
(cd rust && cargo deny fetch db --config ../deny.toml)
```

The installer checks prerequisites before enabling `.githooks` with
`core.hooksPath`. Local dependency checks use `--disable-fetch`. Repeat the
fetch command before a push to check the latest advisories, or whenever
`cargo-deny` reports a missing or stale database.

## Entry Points

| Action | Command path | Runner mode |
| --- | --- | --- |
| Commit | `.githooks/pre-commit` -> `sh scripts/ci-local.sh --mode pre-commit` | `pre-commit` |
| Push | `.githooks/pre-push` -> `sh scripts/ci-local.sh --mode pre-push --push-stdin-file <tmp>` | `pre-push` |
| Manual pre-commit | `sh scripts/ci-local.sh --mode pre-commit` | `pre-commit` |
| Manual pre-push | `sh scripts/ci-local.sh --mode pre-push` | `pre-push` |
| Full local battery | `sh scripts/ci-local.sh --mode full` | `full` |
| Hosted PR | `.github/workflows/clones.yml` | source checks on `ubuntu-24.04` |
| Integrated batch or tag | `.github/workflows/quality.yml` | `pre-push` on `macos-15` (manual dispatch accepts `-f intel=true` for one `macos-15-intel` runner if ARM capacity is unavailable) |

The bundled job checks Fleet TLS over loopback before compiling the workspace.
The same native test also runs in the full Swift suite. On Intel the job
verifies upstream archive hashes and uses the pinned Python 3.12 wheels in
`scripts/semgrep-intel.txt` to avoid building tools from source. When changing
tool versions, update the checksums in `scripts/install-intel-tools.sh` and
verify the wheels on Intel. The default Apple Silicon path uses Homebrew.

## Running Tests Directly

The gate runner is the supported path, but the underlying suites can be run
directly while iterating.

### Rust

Run the same two locked test passes as the default pre-push gate. The first
pass includes the runtime crates, MCP and the helper. The second isolates
`uniffi-bindgen-swift` so its generator features stay out of the runtime
dependency graph. Both passes use one test thread per test binary.

```sh
sh scripts/test-rust-workspace.sh
```

For a single crate, keep MCP and helper tests serial to match the gate. Each
MCP storage fixture owns its SQLite index and shares it with its own workers.
The report cache remains process-wide.

```sh
cargo test --locked --manifest-path rust/Cargo.toml -p aetower-core -- --test-threads=1
cargo test --locked --manifest-path rust/Cargo.toml -p aetower-mcp -- --test-threads=1
cargo test --locked --manifest-path rust/Cargo.toml -p aetower-helper -- --test-threads=1
```

### Rust line coverage

Use the LLVM tools from the pinned Rust compiler to measure test binaries
without changing the build used by the regular gate.

```sh
rustup component add llvm-tools-preview
python3 -B scripts/measure-rust-coverage.py
```

The two feature graphs compile in `rust/target/coverage`. The runner collects
Cargo's test executables, runs them serially with temporary home directories
and merges only profiles from that run. It counts instrumented `.rs` files
under each workspace crate's `src/`, including inline test modules. Dedicated
test files (`tests/`, `tests.rs`, `*_tests.rs`), doctests, build scripts and
dependencies are outside that metric. Keep the system temporary directory
outside any Git worktree so storage fixtures do not inherit repository
protections. Linux results omit macOS-only code. Use the regular test gate for correctness
and timing.

### Swift line coverage

```sh
sh scripts/build-rust.sh
sh scripts/measure-swift-coverage.sh
```

SwiftPM uses a separate `tmp/swift-coverage` scratch directory. The report
counts instrumented files in AetowerUI, AetowerBridge and AetowerApp. A dash
means the exported profile contains no measured lines for a target. Generated
bindings and XCTest files are excluded.

The [Test coverage workflow](../.github/workflows/coverage.yml) runs both
reports on release tags or by manual dispatch, with read-only repository
access. The job summaries show covered and measured line counts. A successful
run confirms the tests and measurements completed. Review the counts and
unmeasured targets before drawing conclusions about test quality.

### Swift

Build the Rust bridge before running `AetowerUITests`. This creates
`libaetower_ffi.dylib` and prepares the Swift bindings and module map.

```sh
sh scripts/build-rust.sh
/usr/bin/swift test --package-path macos --scratch-path "${SWIFT_BUILD_DIR:-$PWD/macos/.build}"
```

SwiftPM builds the app and runs the tests in one invocation. The runner uses
`macos/.build` by default and respects `SWIFT_BUILD_DIR`. The package links
the matching debug or release library directly from `rust/target`.

### Runner aliases

- `--mode prepush` maps to `pre-push`
- `--mode prepush-full`, `--mode local`, and `--mode cloud-parity` map to
  `full`
- `--full` forces `full`

## Scope Model

### Pre-commit scope

`pre-commit` uses:

```sh
git diff --cached --name-only --diff-filter=ACMR
```

Only added, copied, modified, or renamed staged files are considered for
changed-file gates. Generated bindings, local caches, `dist/`, SwiftPM build
output, and Rust target output are excluded by a mix of `.gitignore`,
path-specific gate filters, and `quality-guard`.

### Pre-push scope

`.githooks/pre-push` captures the update lines Git provides on stdin and passes
them to the runner through `--push-stdin-file`. The runner uses the pushed
remote SHA as the commit-range base for commit-range checks such as `gitleaks`.

When push stdin is unavailable, the runner resolves a fallback base in this
order:

1. The current upstream branch.
2. `origin/HEAD`, `origin/master`, then `origin/main`.
3. `master`, then `main`.
4. `HEAD~1`.
5. `HEAD`.

Pre-push intentionally runs the full local integration surface. Aetower is a
native system monitor with Swift, Rust, FFI, packaging, Sparkle, local MCP, and
runtime observability surfaces; small changes can break integration behavior
outside the directly changed file set.

### Dirty worktree policy

Before `pre-push` and `full`, the runner checks whether the working tree or
index is dirty.

- If clean, the run proceeds.
- If dirty and an interactive TTY is available, the runner asks before
  continuing.
- If dirty and no TTY is available, the run fails unless
  `AETOWER_SKIP_DIRTY_WORKTREE_CONFIRM=1` is set.

This prevents a push gate from validating a state that is not actually what is
being pushed.

## What Pre-commit Checks

Pre-commit is intentionally strict and staged-file focused. Warnings block the
commit.

| Gate | Runs when | What it checks |
| --- | --- | --- |
| `quality guard` | Always | Diff-level anti-slop and safety checks: secrets, placeholder markers, unsafe Swift patterns, hardcoded SwiftUI colors outside design tokens, production Rust panic shortcuts, risky dependency additions, suspicious dumping-ground filenames, and shell syntax for changed scripts/hooks. |
| `build pipeline tests` | Selected build, packaging, CI or test scripts change | Python test discovery under `scripts/tests`, including compiler fixtures. |
| `gitleaks (staged)` | Always | Staged secret scan with redacted output. |
| `swiftlint (<file>)` | Swift source files are staged | Strict SwiftLint on changed Swift files, excluding generated bindings. |
| `semgrep (changed files)` | Swift/Rust/script/hook files are staged and Semgrep is healthy | Local Semgrep quality rules against changed files. |
| `cargo fmt --check` | Rust files or Rust formatting/toolchain files are staged | Workspace Rust formatting. |
| `cargo clippy (<pkg>)` | A Rust crate is affected | Targeted crate clippy with warnings denied. |
| `cargo test (<pkg>)` | A Rust crate is affected | Targeted crate tests with one test thread. |
| `cargo clippy (workspace)` | Rust manifests, lockfile, toolchain, or bridge scripts change | Full workspace clippy with warnings denied. |
| `cargo test (workspace)` | High-impact Rust files change | Both serial passes in `scripts/test-rust-workspace.sh`. |
| `build Rust bridge` | FFI, generated bindings, bridge code, or Rust build scripts change | Rebuilds Rust FFI and Swift bindings. |
| `swift build` | Swift package files are staged | SwiftPM build against the macOS package. |
| `benchmark smoke` | Hot-path runtime crates change | Short enforced performance budget smoke. |
| `shellcheck` | Scripts or hooks are staged | `shellcheck --severity=warning` over the staged shell files. Skipped when the binary is absent. |

## What Pre-push Checks

Pre-push is intentionally full-surface. It is the local equivalent of CI.

| Gate | What it checks |
| --- | --- |
| `quality guard` | Full-repo quality guard, including duplicate-block detection against changed files. |
| `cargo deny` | Mandatory dependency preflight checks advisories, bans, sources and generator-only dependency isolation. |
| `build pipeline tests` | Python test discovery under `scripts/tests`, including compiler fixtures. |
| `gitleaks (commits)` | Commit-range secret scan from push base to `HEAD`. |
| `swiftlint` | Full Swift source lint, excluding generated bindings. |
| `shellcheck` | Full `shellcheck --severity=warning` over `scripts/` and `.githooks/`. Skipped when the binary is absent. |
| `semgrep` | Full Semgrep scan across Swift UI/app/bridge code, Rust crates, and scripts when Semgrep is healthy. |
| `cargo fmt --check` | Workspace Rust formatting. |
| `cargo clippy` | Workspace Rust clippy with warnings denied. |
| `cargo test (workspace)` | Runs `scripts/test-rust-workspace.sh` with MCP and helper tests serial and the Swift generator isolated. |
| `build Rust bridge` | Rust bridge and generated Swift binding rebuild. |
| `FFI binding is up to date` | Checks the regenerated Swift file and C header against the committed bindings. |
| `swift test` | Builds all products and runs `AetowerUITests` after the Rust bridge check. A separate `swift build` is skipped on unfiltered runs. |
| `benchmark budget` | Enforced synthetic runtime budget. |
| `telemetry smoke` | Real OTLP/HTTP loopback export verification. |
| `package smoke` | Builds or restores `dist/Aetower.app`, then checks its signature, bundled notices and other required resources. |

## What Full Adds

`full` runs everything in `pre-push`, then adds:

| Gate | What it checks |
| --- | --- |
| `local operator smoke` | Packaged-app MCP/operator smoke against the bundled helper. |
| `cargo audit` | Runs `sh scripts/check-dependencies.sh --audit` when `cargo-audit` is installed. A failed audit stops the run. |

## Techniques That Keep It Fast, Strong, and Predictable

### Single runner

All gates live in `scripts/ci-local.sh`. New checks should be added there
rather than hidden inside hook files. The hook files should stay thin and only
select the correct runner mode.

### Explicit scope decisions

Pre-commit is scoped to staged files. Pre-push is full-surface by design.

That trade-off is intentional: pre-commit should stay fast enough to run often,
while pre-push should catch native integration failures that only appear after
Rust, Swift, FFI, packaging, Sparkle, and MCP surfaces are assembled together.

### Fail-fast execution

The runner executes gates sequentially and stops at the first failure. Later
gates depend on earlier contracts; for example, package smoke should not run if
the Rust bridge cannot be rebuilt.

### Verbose command logging

Every executed gate prints:

- stable gate label
- exact command line
- pass/fail result
- duration

Skipped scope gates print an explicit skip reason.

### Summary table

Every run ends with a quality summary:

- gate status
- gate duration
- percentage of measured runtime
- skip or failure detail when relevant
- total runtime
- ran, passed, skipped, and failed counts
- log path for non-commit runs

### Forensic logs

`pre-push` and `full` tee output to:

```text
logs/quality-<mode>-<timestamp>.log
```

`pre-commit` does not create logs to avoid flooding the repository during
frequent commit cycles. The `logs/` directory is ignored by Git.

### Targeted artifact reuse

The `package smoke` gate uses a narrow local cache under:

```text
.aetower-cache/quality/package-smoke/
```

The cache stores the packaged `Aetower.app` and `Aetower.zip` after a successful
package smoke. A later run can restore them when the package key still matches.
The key includes:

- current `HEAD`
- Swift, Rust, and Cargo versions
- package-relevant environment such as bundle id, version, build number, signing
  identity, Sparkle feed values, and helper inclusion
- Swift package inputs
- Rust crate inputs and lockfile
- packaging, Rust bridge, package-smoke, and cache-wrapper scripts
- explicitly configured entitlement files

Even on a cache hit, `scripts/smoke-package.sh` still verifies the restored app
with `codesign --verify --deep --strict`. The cache only skips rebuilding; it
does not skip bundle validation.

The cache is disabled automatically for notarization/stapling runs because
those should always produce fresh artifacts. To disable it manually:

```sh
AETOWER_QUALITY_DISABLE_CACHE=1 sh scripts/ci-local.sh --mode pre-push
```

The cache keeps the five most recent package entries by default. Override this
when needed:

```sh
AETOWER_PACKAGE_SMOKE_CACHE_KEEP=2 sh scripts/ci-local.sh --mode pre-push
```

### Runtime filters

The runner supports narrow reproductions:

```sh
sh scripts/ci-local.sh --mode pre-push --include "swift build"
sh scripts/ci-local.sh --mode pre-push --include "cargo test (aetower-mcp)"
sh scripts/ci-local.sh --mode pre-push --skip "package smoke"
sh scripts/ci-local.sh --mode pre-push --iterations 4
```

Use exact labels separated by commas. A skip takes priority over an include.
With filters, `swift build` and `swift test` are separate labels. Naming a
Rust test label selects the split schedule, with separate
`cargo test (aetower-mcp)` and `cargo test (aetower-helper)` steps. The
`cargo test (workspace)` label in that schedule excludes those two crates.
Use the unfiltered mode to reproduce the complete integration gate.

### Rerun hints

When a gate fails, the summary includes the command that can be rerun directly.
This makes hook failures reproducible without searching through shell code.

## Packaging Smoke

Run package verification directly:

```sh
sh scripts/smoke-package.sh --rebuild
```

Run the quality-gate package smoke with cache support:

```sh
sh scripts/quality-package-smoke.sh
```

To also launch the packaged app briefly and verify the process comes up:

```sh
sh scripts/smoke-package.sh --rebuild --launch
```

## Local Operator Smoke

To launch the packaged app if needed and verify the bundled MCP helper end to
end:

```sh
sh scripts/local-operator-smoke.sh --rebuild
```

This validates:

- packaged app startup
- MCP `initialize`
- `aetower_current_snapshot`
- `aetower_diff_snapshots`
- `aetower_entity_process_tree`
- one dynamic profiling call through `aetower_profile_entity`

## Telemetry Smoke

To exercise OTLP export against a real local loopback collector:

```sh
sh scripts/telemetry-smoke.sh
```

This starts a temporary in-process HTTP receiver through `aetower-bench`,
verifies that Aetower sends a real OTLP/HTTP payload to `/v1/metrics`, and
fails if the exporter cannot deliver or the payload is malformed.

## Runtime Profiling

For live packaged-app CPU and memory profiling outside the synthetic harness,
see [Runtime Profiling](runtime-profiling.md).

For a long-running enforced soak with telemetry smoke and optional release
preflight:

```sh
sh scripts/soak-local.sh --rebuild --launch
```

## Release Packaging

For Developer ID signing and optional notarization, see
[Distribution](distribution.md) and
[Direct Download Release](direct-download-release.md).

## Reclaiming Local Disk

Cargo, SwiftPM, local quality caches, the packaged app, and profiling tmp dirs
can accumulate several GB. Inspect or delete them with:

```sh
sh scripts/clean-local.sh          # dry-run, reports sizes
sh scripts/clean-local.sh --yes    # actually delete
```

The script targets `tmp/`, `.aetower-cache/`, `dist/`, `rust/target/`, and
`macos/.build/`. It never touches user state under
`~/Library/Application Support/Aetower/`.

## Tooling Expectations

Use macOS 15 or later, Xcode with Swift 6 and the macOS 15 SDK or newer,
the Rust toolchain in [rust-toolchain.toml](../rust-toolchain.toml) with
Rustfmt and Clippy, Python 3.11 or later, and Node.js with Fetch and Web
Streams. Use a current Node LTS release for the Worker tests.

Install the command-line tools and match the `CARGO_DENY_VERSION` pin in
the hosted workflow.

```sh
brew install gitleaks swiftlint semgrep shellcheck jq ripgrep
cargo install cargo-deny --version 0.19.0 --locked
```

A yanked registry release blocks the dependency gate. Review the upstream
change, update the affected packages in the lockfile, then rerun the serial
Rust suite and check persisted data and public wire formats for compatibility.

`cargo-deny` is required for pre-push and full runs. Both it and the
optional `cargo-audit` cross-check use [deny.toml](../deny.toml) for reviewed
exceptions. Each entry needs a RustSec ID and a reason. The preflight also
rejects `basic-toml` in the runtime and build dependencies of any workspace
crate outside the Swift generator. Install the optional cross-check with
`cargo install cargo-audit --locked`.

`semgrep` is wired into the hooks, but the script skips it explicitly if the
local binary cannot start cleanly. That keeps the gate strict when the tool is
healthy without making commits fail for unrelated local certificate/runtime
breakage.

## Operational Guidance

Use the default hooks for normal work:

```sh
git add .
git commit -m "feat: ..."
git push
```

Run gates manually when debugging:

```sh
sh scripts/ci-local.sh --mode pre-commit
sh scripts/ci-local.sh --mode pre-push
sh scripts/ci-local.sh --mode full
```

Bypass Git hooks only for emergencies:

```sh
git commit --no-verify -m "wip: emergency fix"
git push --no-verify
```

The expected policy is to fix the underlying quality failure and rerun the same
gate, not to make `--no-verify` part of the normal workflow.

## Recommendation

Keep the cache policy targeted. Package-smoke artifact reuse is currently the
right boundary because the restored bundle is still verified and the cache key
is package-specific. Avoid a broad, generic "skip any passing gate by hash"
cache until the runner has a richer registry with per-gate input declarations.

The next efficiency work should focus on Swift build reuse and clearer split
points between "fresh package from source" and "verify existing package":

1. preserve SwiftPM build output when bridge/package inputs did not change
2. keep `full` as the place for an explicit fresh-from-source package rebuild
3. report cache hit/miss counts in the quality summary

That will reduce local push time without weakening the integration guarantees
that matter for a native macOS system monitor.

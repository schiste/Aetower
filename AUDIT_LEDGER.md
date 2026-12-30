# Aetower audit ledger

Discovery baseline is `schiste/Aetower`, `master` at `23120fc06eab929e57396b91fd16c998dca3b418`. The opening discovery uses that snapshot. Later entries give locations at the time of each inspection.

See [the integrated assessment](AUDIT_STATUS.md) for measurements and verification gaps across the nine original scorecard categories. The original findings and evidence below remain in chronological order.

Check a box only after both backend and frontend have completed A (manifest and exclusions), B (timed gate with a negative control), C (remediation) and D (tests and diff review). Work in order, one topic at a time, backend first in separate PRs per `AGENTS.md`. Keep change batches to 3–5 files per commit/PR. Preserve external contracts, including CLI, MCP, FFI, storage, URLs and wire formats.

Green uses direct execution. Yellow limits each turn to one module or directory, with max discovery and xhigh patching. Red requires a transition table or interface design and a frontier planner or human sign-off before lightweight workers modify code.

## Wave 1 · Subtract first

- [x] #4 Dead code, zombie exports and orphan artifacts — green · PRs #70–77
- [x] #13 Bundle, dependency and supply-chain bloat — green · PRs #78–80

## Wave 2 · Harden trust and architectural boundaries

- [x] #11 Configuration hygiene and secret isolation — green · PRs #81–91
- [x] #5 Type safety and boundary validation — green · PRs #92–103
- [x] #12 Redundant defensive checks and silent defaults — green · PRs #104–108
- [x] #14 Architectural layer boundaries — red · PRs #109–117

## Wave 3 · Domain correctness and concurrency

- [x] #1 Implicit state machines and lifecycle flags — red · PRs #118–121
- [x] #7 Error swallowing and silent failures — green · PRs #122–129
- [x] #8 Races and concurrency hazards — red · PRs #130–136
- [x] #9 Duplicate business logic and semantic drift — red · PRs #137–151

## Wave 4 · Latency, CPU and memory

- [x] #2 Memory leaks and resource cleanup — yellow · PRs #152–162 and #164–169
- [x] #3 Data fetching, I/O cascades and sequential async work — yellow · PRs #170–182
- [x] #6 Over-fetching and payload bloat — green · PRs #183–194
- [x] #10 CPU hotspots and render thrashing — yellow · PRs #195–206
- [x] #15 Cache invalidation, stampedes and memory bounds — yellow · PRs #207–224

## Wave 1 · #4 · Phase A

### Repository and tooling

- `rust/Cargo.toml:1` defines 22 Rust 2024 workspace members. `rust-toolchain.toml:2` pins 1.92.0. The backend includes binaries, libraries, build and release tools, SQLite storage and the native bridge.
- `macos/Package.swift:19` defines a Swift 6 package for macOS 15. The app depends on AetowerUI and AetowerBridge, which links to generated AetowerBindings through the FFI system library. AetowerUITests is a separate root.
- `wrangler.toml:2` serves the assembled Cloudflare Pages directory. There is no tracked package.json, TypeScript workspace or JS package runner.
- CI uses `.github/workflows/quality.yml:47,65` for existing reachability checks. See `scripts/ci-local.sh:641` for the full gate, including SwiftLint, Semgrep, Clippy, Rust tests, generated binding checks and Swift tests. The Rust suite uses `scripts/test-rust-workspace.sh`, Swift uses `swift test --package-path macos` after the Rust build, and Python tests live in `scripts/tests/`.

### Scope and method

This is a read-only discovery report. Only this ledger was created. No deletion, gate change, build or source edit was made. The checkout was a fresh, shallow clone of the default branch. The local Aethyme broker and Explore commands were unavailable, so session coordination and peer freshness are unknown. Evidence comes from the checked-out revision, independent of prior audit reports.

- Backend roots under `rust/crates/` are `aetower-cli/src/main.rs:120`, `aetower-helper/src/main.rs:95`, `aetower-mcp/src/main.rs:12`, `aetower-bench/src/main.rs:16`, `uniffi-bindgen-swift/src/main.rs:1`, `aetower-ffi/build.rs:1` and `aetower-ffi/src/lib.rs:1076`. Traced module declarations, test roots, dependencies, re-exports, handler references, generated names and startup paths across 95 Rust files. The MCP binary proxies stdio to a socket. The app starts the server through the bridge.
- Frontend roots include `macos/Sources/AetowerApp/AetowerApp.swift:1091,1136,1282,1294` (main app, tabs, HUD and menu bar), SwiftPM resources and tests. Checked 97 handwritten Swift sources and 31 Swift test sources. Checked the generated binding separately for foreign calls.
- Web roots include `site/index.html:1`, `scripts/prepare-cloudflare-site.sh:20–27`, `scripts/build-site-pages.py:485–609` and `infra/release-router/wrangler.jsonc:10,15–18`. Ran the page generator with directory creation and writes intercepted in memory. Parsed 35 distinct output pages and the standalone homepage separately. Compared classes, selector ancestry, CSS variables and asset paths. No client script injects classes.
- Searches included `pub use`, `pub fn`, `mod`, `#[cfg(test)]`, `#[uniffi::export]`, `@main`, `#selector`, `@objc`, `Bundle.module`, `@State`, `#[deprecated]`, `#if false`, `rollout`, and commented declaration/statement prefixes. Checked suspected names with whole-word searches across source, tests, scripts, docs and generated files. Separated reads from initializer labels, assignments, forwarding calls and identically named symbols. Used Python AST name loads for build tools and checked sourced shell functions and script references.

### Existing CI baseline

| Read-only command | Wall time, one local run | Result and blind spots |
| --- | ---: | --- |
| `python3 -B scripts/check-rust-reachability.py` | 0.136 s | Exit 0. Lines 39–64 count identifiers across tests and re-exports. Equal names can mask unrelated exports. The export scan exempts the entire FFI crate. |
| `python3 -B scripts/check-ui-reachability.py` | 0.231 s | Exit 0. Lines 19–29 and 49–50 inspect private declarations in AetowerUI only and count writes and comments. Lines 32–44 scan shell CSS against pooled HTML and generator text, missing homepage-only rules and template-specific mismatches. |

These are existing checks on Linux with Python 3.12.14. Cargo, rustc and Swift are absent. No native typecheck, unit or integration suite, feature build, UI exercise or synthetic gate test was run in Phase A. Source observations establish repository use only. Confirm platform behavior on macOS before cleanup.

### Backend manifest

Rust paths in this table are relative to `rust/crates/`. Confidence describes the observed reference pattern. Risk describes changing it.

| ID and location | Evidence and consequence | Confidence / risk | Proposed action |
| --- | --- | --- | --- |
| B1 · `aetower-core/src/attribution.rs:1`, `friction.rs:1`, `identity.rs:1` in the same directory | Each private module consists of a wildcard re-export. `lib.rs:3,10,12` loads them for `bench.rs:6` and `pipeline.rs:5`. Live indirection obscures ownership. | High / low | Replace the three module declarations with private crate aliases and retire only the forwarding files. Keep `lib.rs:15–22` unchanged. |
| B2 · `aetower-core/src/collector.rs:1`, `aetower-core/src/history.rs:1` | Same forwarding pattern wired at `lib.rs:6,11`. `engine.rs:31–32,2289` needs the types, including CollectorConfig. | High / low | Use private crate aliases in a second batch. Preserve all type identities and external re-exports. |
| B3 · `scripts/build-site-pages.py:23` (repo root) | Unused `sys` import. No AST load. | High / low | Drop the import. |
| B4 · `scripts/build-site-pages.py:360` (repo root) | Markdown renderer enumerates lines but never reads `index`. | High / low | Iterate over lines directly. Compare rendered pages byte for byte with the date fixed. |

### Backend contract holds

| Location under `rust/crates/` | Evidence | Confidence / risk | Disposition |
| --- | --- | --- | --- |
| `aetower-mcp/src/reports/repository_scorecard.rs:133,137,164` | `repository_scorecard_json` calls the timeout wrapper. Neither that chain nor `repository_scorecard_json_from_scorecard_json` has an independent workspace caller. The tool and FFI use the cached path at `src/tools/repository.rs:36` and `aetower-ffi/src/lib.rs:1891`. | High / high | Retain public exports at `aetower-mcp/src/lib.rs:63–66`. External callers cannot be ruled out. |
| `aetower-mcp/src/reports/storage/report.rs:370` | `storage_hygiene_deep_scan_json` appears in re-exports at `reports/storage/mod.rs:615` and `lib.rs:69` only beyond its declaration. | High / high | Preserve the library entry point. |
| `aetower-core/src/lib.rs:17,19` | Public aliases `apply_friction` and `resolve_identity` have no direct workspace users. The underlying operations remain live. | High / high | Keep the aliases when flattening B1–B2. |
| `aetower-diagnostics/src/lib.rs:446` | `flush_persistence` has seven test callers at lines 997–1540. The private flush also serves `read_recent` at 597. | High / high | Keep the public method pending API review. Only consider test scoping if internal ownership is established. Never remove the live flush. |
| `aetower-ffi/src/lib.rs:1742` | `storage_hygiene_json` has generated Swift declarations at `macos/Sources/AetowerBindings/aetower_ffi.swift:756,1428`. The handwritten wrapper calls `storageHygieneModeJson` at `macos/Sources/AetowerBridge/EngineBridge.swift:268`. | High / high | Preserve the UniFFI ABI and generated sources. |

### Native frontend manifest

Paths start at `macos/Sources/AetowerUI/` unless another target is named. SwiftPM lists only the executable as a product at `macos/Package.swift:24–26`. Treat all public declarations as holds until their external use is resolved.

| ID and location | Evidence and consequence | Confidence / risk | Proposed action |
| --- | --- | --- | --- |
| F1 · `macos/Sources/AetowerApp/AetowerApp.swift:243,258` | Private `capabilityStateLabel` and `capabilityHealthLabel` have no callers in their file. The Settings and Chau7 views use their own helpers at `SettingsView.swift:1988–1989` and `Chau7View.swift:428`. | High / low | Remove only the two unused app definitions. |
| F2 · `MonitorListCore.swift:53` | `SortKey.usesMetricValue` has no read. It duplicates a sort classification that must be kept in sync. | High / low | Remove the computed property. Preserve sort cases, titles and ordering. |
| F3 · `GitHubOAuthDeviceClient.swift:10` | `verificationURL` has no read. `GitHubOAuthConnectorView.swift:163,259–261` uses `verificationURI` directly. | High / low | Drop the computed URL only. Keep the device flow and URI field. |
| F4 · `RepositorySummaryModel.swift:173,190,198` | `scorecardCaveat`, `hasGitHubProviderAttention` and `hasCloudflareProviderAttention` only appear at declaration. Unrendered messages and thresholds can drift. | High / low | Remove these getters only. Retain raw scores and live attention policy. |
| F5 · `ProcessTreeView.swift:54,626` | Private `ProcessTreeNode.isLast` is never read. Its argument asks for `treeNodes.count` per row. The getter at line 61 builds the tree. | High / low | Drop the argument and property. Keep the current row identity and ordering at line 51. |
| F6 · `AppState.swift:746,887,2077` | `lastObservedSequence` is initialized and overwritten without a read. | High / low | Remove only this field and its writes. Leave the live sequence checks intact. |
| F7 · `AppState.swift:56–58` | `StorageEstimateStatus.dirtyPathCount`, `lastChangeMillis` and `lastRefreshMillis` are populated at lines 64–66, 2253–2304, 2689–2730, 4699–4701 and 4865–4867. Consumers at `StorageView.swift:519–591` and tests use title, confidence and detail. | High / medium | Remove unused status fields and initializer arguments. Keep journal reads needed by refresh logic, detail text and diagnostics. Verify any eliminated calls are side-effect free. |
| F8 · `StorageView.swift:183–185` | `reclaimListMode`, `selectedReclaimFilePath` and `selectedReclaimFolderPath` are write-only at 1647–1649, 1693–1695, 1709–1711 and 1727–1729. No binding consumes them. | High / medium | Remove obsolete state and writes. Preserve the empty-sample explanation at 1651, filters and search. Check selection and navigation manually. `StorageReclaimPolicy.swift:3` still has a test at `macos/Tests/AetowerUITests/StorageReclaimPolicyTests.swift:60`. |

### Native frontend holds

| ID and location | Evidence and consequence | Confidence / risk | Proposed action |
| --- | --- | --- | --- |
| H1 · `EntityDetailView.swift:290` | No app, preview or test construction. The monitor renders its inspector inline at `MainListView.swift:553–594`. The only outside name references are `AgentPresentation.swift:4` and `scripts/quality-guard.py:25`. `EnergyTranslation.swift:54,89` is used only by this tree at lines 689 and 646. | High / medium | Confirm the public view is internal to the executable before retiring the tree, two dependent helpers, comment and allowlist entry together. Preserve the active inspector. |
| H2 · `DesignSystem/AetowerComponents.swift:9,59` | No constructors for `AetowerStorageOwnershipSegment` or `AetowerStorageReclaimMark`. Only these consume `DesignSystem/DesignTokens.swift:49,51,52,130`. | High / medium | After public-surface review, prune only that group. Preserve owner and strata marks at `StorageView.swift:4219,4328` and minimum width used by the impact bar at `AetowerComponents.swift:133`. |
| H3 · `DesignSystem/DesignTokens.swift:28,44,47,99,163,167,178` | No code users for `pill`, `sidebarWidth`, `storageLegendMinWidth`, `frictionLabel`, `rowHover`, `cardHover`, `trendArrow`. Comments mention pills. | High / medium | Retain pending API review. If internal, remove these declarations individually without changing live styling. |
| H4 · `AppState.swift:501`, `LocalMcpController.swift:18,98,156` | The controller writes a timestamp read only by the unconsumed public `localMcpLastHealthCheckDate` projection. | High / medium | Review the projection and timestamp together. Preserve health checks and scheduling. |
| H5 · `AppState.swift:533,3123`, `RuntimeDiagnosticsModels.swift:96` | Public `uiRefreshTelemetry` is populated without an app or test read. The separate telemetry window and event path are active. | High / medium | Verify observation and client use before removing the summary projection. Keep event recording at `AppState.swift:3106,3151`. |
| H6 · `macos/Sources/AetowerBridge/EngineBridge.swift:31,59,158,164` | No app, UI or test caller for `latestUiSnapshotIfNewer`, `latestSequence`, `setFanMinRpm`, `resetFanAuto`. | High / high | Preserve these public bridge methods and their native endpoints. |
| H7 · `macos/Sources/AetowerBridge/EngineBridge.swift:262,271,286,307,315` | Same result for `storageHygieneJSON`, `storageHygieneIndexedJSON`, `repositoryWorkspaceRefreshJSON`, `storageHygieneOverviewJSON`, `storageHygieneActionsJSON`. | High / high | Preserve the wrapper contracts. Forwarding to a generated method does not establish an upstream caller. |
| H8 · `macos/Sources/AetowerBridge/EngineBridge.swift:466,505,509,531` | Same result for `loadHistoryPage`, `maintainHistoryStore`, `latestDiagnostics`, `exportDiagnosticsJSON`. | High / high | Preserve the public methods and generated bindings. |

### Web frontend manifest

| ID and location | Evidence and consequence | Confidence / risk | Proposed action |
| --- | --- | --- | --- |
| W1 · `site/index.html:52` | `--purple-deep` has one definition and no consumer. | High / low | Remove this custom property. |
| W2 · `site/index.html:508` | `.stop-copy > p .mono` matches zero nodes in four tour paragraphs. Three list items use the separate rule at 528. | High / low | Remove lines 508–511 only. |
| W3 · `site/templates/shell.html:70` | No generated page uses class `mono`. The homepage has its own stylesheet. | High / low | Remove just the selector from the list. Retain the `code` rule at 71. |
| W4 · `site/templates/shell.html:90` | No generated page uses class `brand-text`. The homepage uses its own rule at `site/index.html:116,972`. | High / low | Remove the shell rule at 90–95. Retain homepage styling. |

### Exclusions and negative findings

- All 49 unique MCP descriptors have handlers. Listing and dispatch share the registry at `rust/crates/aetower-mcp/src/tools/descriptors.rs:128–161` via `src/lib.rs:1370–1373,1403`. Preserve operator-only entries, function pointers and the socket startup at `rust/crates/aetower-ffi/src/lib.rs:1581`. The adapter registry in `rust/crates/aetower-core/src/adapters.rs:361,424,435,802` is live.
- SQLite startup at `rust/crates/aetower-persistence/src/lib.rs:524–526` reaches configuration and migration at 2079–2144. No orphan migration or ORM model was established. No unbound Rust module or unreferenced direct Cargo dependency name surfaced. Name presence alone cannot prove use in every build configuration.
- Preserve cross-crate fixtures such as `rust/crates/aetower-model/src/process.rs:85`. A local test-only configuration would hide this helper from downstream test builds. Preserve UniFFI exports, generated Swift and C, the re-export at `macos/Sources/AetowerBridge/EngineBridge.swift:1` and platform-specific implementations.
- All eight `WorkspaceTab` cases at `macos/Sources/AetowerUI/Navigation/NavigationModel.swift:16–24` are mounted at `macos/Sources/AetowerApp/AetowerApp.swift:1138–1194`. Preserve URL, CLI and accessibility slugs. Keep AppKit callbacks, `LagMonitor.swift:62,95` (selector), `AethymeAgentContractKit.swift:137` (bundle lookup), Codable fields and SwiftUI protocol requirements.
- All six site PNGs are referenced at `site/index.html:22,1011,1081,1110,1139,1169`. Preserve brand assets copied by `scripts/prepare-cloudflare-site.sh:14–15,49–63` and the dashboard linked at `docs/observability.md:13`. No orphan web page was confirmed. Preserve the Worker default handler at `infra/release-router/src/worker.js:22–23`, HTMLParser callbacks at `scripts/check-site-config.py:19,25,29` and shell functions sourced across CI files.
- No confirmed permanent rollout switch, commented-out executable block or deprecated unbound handler surfaced. Dynamic usage, external consumers and unbuilt platform variants remain limitations.

### Phase boundary

**A complete for this snapshot. B, C and D pending.** There are 16 proposed cleanup groups (B1–B4, F1–F8, W1–W4). Holds are excluded from that count. No later topic has started.

For B, extend the existing pre-build scripts before touching production code. Start with a synthetic private wildcard forwarding module and a legitimate public re-export control. Then cover unused build-script names, private app declarations, write-only state and separate homepage versus generated-page selector checks. Preserve framework callbacks and generated names. Record actual failure diagnostics and wall times under two seconds. Use native compiler checks for cases where text alone is ambiguous.

In C, keep backend and frontend separate. For example, split the five Rust forwarding files into groups of three and two with their module declarations, counting gate and test files toward each 3–5 file limit. Do not remove any public contract on the strength of a local search. In D, compare before/after native builds and tests on macOS, rerun the gates, verify binding and rendered-output stability where applicable, and review each diff for contract changes, races and swallowed errors before committing.

### #4 backend · B3–B4 · stages B–D

The Python AST screen in `scripts/tests/test_script_reachability.py` found both unused names in 0.187 s and rejects an unused import and loop index in its fixture. After removal, both tests passed in 0.191 s. The screen checks loads per file, so shadowed names can escape detection. All 35 generated pages and the sitemap matched the baseline byte for byte in memory. Review found no changed route, data flow, error path or concurrency behavior. The full pipeline discovers the test via `scripts/ci-local.sh:591`.

### #4 · Remaining B–D evidence

| Scope | Gate-first evidence | Remediation and review |
| --- | --- | --- |
| B1–B2 · PRs #71–72 | `python3 -B scripts/check-rust-reachability.py` found five private wildcard forwarders in 0.270 s. The second batch removed both interim exemptions. Final clean run 0.196 s. The fixture rejects a private forwarder and accepts public and mixed modules. | Replaced the five files with private crate aliases. All public exports compared identical. Core rustfmt, strict Clippy with `--no-deps`, 68 unit tests and six integration fixtures passed after both batches. Baseline core tests also passed. |
| W1–W4 · PR #73 | `python3 -B scripts/check-ui-reachability.py` identified four unused entries in 0.373 s, rejected `.never-used` in 0.068 s and passed after cleanup in 0.416 s. | Isolated the two stylesheets and checked rendered element paths. Six site tests passed. Home, 35 pages and sitemap matched outside styles. No changes to routes, markup, script behavior or asset names. Complex pseudo-classes, attributes and siblings remain outside this check. |
| F1–F8 · PRs #74–75 and final state batch | `python3 -B scripts/check-swift-usage.py` reported 17 unread declarations on the original sources in 0.416 s. A synthetic write-only field failed in 0.404 s. Final clean run 0.494 s. | Removed unread helpers, props and state. Preserved process row identity, both journal reads that flush pending events, the empty-sample explanation, filters, live telemetry, score inputs and public interfaces. Four regression cases cover false positives and real failures. Lexical matching can miss aliases, overloads and homonyms. |
| Additional findings | `macos/Sources/AetowerUI/RepositoryView.swift:113,1246,4501` had a homonymous unused property and function. `AppState.swift:641,4915` stored the refresh timestamp solely for the deleted projection. High confidence, low risk. | Removed the two private declarations and initializer argument, then the transitive write-only timestamp. Reviewed error propagation and scheduling. No change to either. |

B3–B4 landed in PR #70. The other public API holds remain excluded. No public API removal was authorized.

Local cross-checks used Rust 1.92.0 and Swift 6.2.1 installed after discovery. The 19 Linux-compatible crates passed 211 tests with four ignored. Full Linux workspace compilation stops at pre-existing macOS `sysctl` and block-size types in MCP (`reports/process/inspection.rs:366,383` and `reports/storage/report.rs:4924`), also blocking CLI and FFI. Dependency-wide Linux Clippy flags a platform-specific cast at `aetower-persistence/src/lib.rs:25`. The Python suite ran 101 tests, 99 passed with the two Darwin-only cases skipped. Swift parsed all eight edited source files. Three OAuth tests passed before and after in an isolated SwiftPM target with FoundationNetworking. macOS CI is the authority for SwiftUI typechecking, full native tests and packaging. Do not infer platform success from local syntax checks.

### #4 integration follow-up · OAuth client guard

Checking the complete audit diff with `python3 -B scripts/quality-guard.py --mode pre-push --diff-base 22bc7d9` exposed six duplicate windows in 0.664 s. The existing guard scans all of any edited UI file. The F3 edit touched GitHubOAuthDeviceClient.swift, where the private request, form and scope helpers at 127, 144 and 155 duplicate CloudflareOAuthPKCEClient.swift at 254, 266 and 277. High confidence, medium risk. Remove duplicate private helpers while retaining the two scope delimiters, ordered form encoding, transport, PKCE and provider errors. Eight portable OAuth tests passed before extraction.

Extracted shared form construction and ordered token trimming, retaining provider-specific splitting. Inlined the single Cloudflare token POST while retaining its status check before decoding. The existing working-tree guard passed in 0.528 s. The nine portable OAuth tests passed including an encoding and ordering control. The Linux harness added FoundationNetworking and excluded the unchanged Security/CryptoKit generator and its challenge test. No Apple security behavior was exercised. Swift frontend parsing and both UI gates passed.

### #4 outcome

Merged in PRs #70–77 through `593c5d4`. The delayed #74 run exposed the OAuth duplicate windows described above. The combined #77 macOS 15 quality job (162156491527) passed, including the native pipeline. `bash scripts/check-clones.sh 22bc7d9` with jscpd 5.5.0 passed locally with zero new fingerprints (Swift 57 → 55, Rust 265 → 265). The hosted duplication retry was queued at merge. The merged tree matched the verified #77 head. Public holds, dynamic consumers and scanner limitations remain documented. This completes the bounded cleanup, with no numerical grade inferred.

## Wave 1 · #13 · A · Dependency and bundle discovery

Baseline `593c5d4`. Inspected the locked normal and feature trees, manifests, app imports, signing and copy steps, HTML references and gzipped generated pages. Existing `python3 -B scripts/check-runtime-features.py` passed in 0.039 s but omitted sysinfo. The existing site budget test passed in 0.106 s and covered the homepage and six checked-in PNGs.

| Finding | Evidence, risk and proposed fix |
| --- | --- |
| B13 · `rust/Cargo.toml:36` | High confidence, low risk. The sysinfo 0.38.4 `disk` feature includes the unused Disk/Disks API. `aetower-collector/src/lib.rs:575–576,918` needs process I/O, provided by `system`. Physical sampling at 457,1834–1851 uses a platform implementation. Remove disk only and cap explicit features including inherited and target dependencies. |
| M13 · `macos/Sources/AetowerApp/AetowerApp.swift:3` | High confidence, low risk. Redundant Sparkle import bypasses the updater wrapper. Restrict imports and bound copied resources at 64 KiB against 55,962 bytes across 21 files. This is a resource budget, not a compiled binary measurement. |
| W13.1 · `site/index.html:12,175,911`, `site/templates/shell.html:9,140,482`, `scripts/prepare-cloudflare-site.sh:55–64` | The 28 px header and favicon eagerly request a 560,109-byte 1024 px preview on every page. High confidence, low risk. Generate a smaller web icon, preserve the old URL and enforce a 64 KiB ceiling. |
| W13.2 · `site/index.html:1004,1074,1103,1132,1162` | Five 1600 px screenshots total 1,800,318 bytes. High confidence, medium visual risk. Offer responsive sizes and preserve lazy loading, aspect ratios and the original fallback. Savings depend on viewport and pixel density. |
| W13.3 · `scripts/tests/test_site_budget.py:19–26` | High confidence, low risk. A homepage-only check misses 35 generated pages. Retain the 12 KiB home limit (11,800 bytes now), gate generated pages at 48 KiB gzipped (largest 40,757 bytes) and test script rejection. |

Preserve security, codec and accessibility dependencies. The CLI exposes manpages and completion commands. UniFFI generation is isolated in `scripts/test-rust-workspace.sh:6–14`. Sparkle 2.10.0 is the sole SwiftPM dependency and is required by `UpdaterController.swift:12–30` and signed packaging at `scripts/package-macos.sh:208–214,278–290`. Keep the native bridge and the dynamically loaded resource kit. The site has no executable JavaScript bundle or runtime npm dependencies. No heavy browser import to split was found.

### #13 backend · B–D

`python3 -B scripts/check-runtime-features.py` rejected sysinfo/disk in collector and core in 0.047 s and passed in 0.043 s after removal. Synthetic inherited aliases, target-specific features, defaults and dev-only controls passed in 0.122 s. The locked dependency graph retains system, network and user. Unit and integration tests passed before and after (85 passed, two ignored), as did strict targeted Clippy. `cargo check --locked --manifest-path rust/Cargo.toml -p aetower-collector --target aarch64-apple-darwin --all-targets` passed. No lockfile, public types, process metrics, scheduling or error paths changed. CLI transport depends on MCP, which also builds report codecs. No measured binary savings justify separating the public transport yet. No runtime byte reduction is claimed from the Cargo feature change.

### #13 native frontend · B–D

`python3 -B -m unittest discover -s scripts/tests -p test_macos_budget.py` rejected the app-target import in 0.281 s. Four tests passed after its removal in 0.197 s. They reject synthetic Sparkle member imports outside the updater, test-only modules in production and a 65,537-byte kit. Swift frontend parsing, Swift usage and UI layer checks passed. The diff preserves the signed framework, update checks, resource loading, error propagation and startup behavior. No launch time or compiled-size claim.

### #13 web frontend · B–D

`python3 -B -m unittest discover -s scripts/tests -p test_site_budget.py` rejected the original favicon in 0.160 s. An executable script on a generated page failed in 0.069 s. Four controls now pass in 0.283 s. The deployment checks all 36 pages, retains original fallback paths and generates a 96 px icon and 800 px screenshot candidates. Staged gzip sizes were 11,896 bytes for home and 40,752 bytes for the largest generated page. The offline integration test checked original bytes and thumbnail dimensions. In a Linux build with ImageMagick 7, the small icon was 12,268 bytes and five responsive candidates totaled 668,191 bytes. These are asset sizes. Actual network savings depend on browser choice. The primary macOS encoder is sips. Packaging requires one of these tools and fails on encoder or budget errors. The full portable test suite passed 109 cases with two Darwin skips. Review found no removed URLs, changes to fallback images, asynchronous work or suppressed conversion errors.

## Wave 2 · #11 · A · Configuration and secret isolation

Discovery based on the #13 candidate `cef430a`. Inspected `env::var(_os)`, `ProcessInfo.processInfo.environment`, logging sinks, telemetry diagnostics, exported JSON, HTML attributes, release flags and proxy forwarding. The entries below describe source paths only. No live credentials were used.

| Location | Evidence, risk and proposed fix |
| --- | --- |
| `rust/crates/aetower-telemetry/src/lib.rs:155,185,207,211,709`, `aetower-core/src/engine.rs:2027,2555` | High. OTLP URLs and transport error text can carry user information, query strings or private paths. Validate runtime overrides like startup, preserve transport input, log only safe categories. |
| `rust/crates/aetower-diagnostics/src/lib.rs:261,483,604`, `aetower-ffi/src/lib.rs:1595,1612` | High. Unfiltered diagnostic fields can enter memory, persisted logs and exports, including local MCP paths. Sanitize at intake and when reading old rows. Retain the schema and public local status reporting. |
| `rust/crates/aetower-core/src/adapters.rs:2270–2282`, `aetower-mcp/src/reports/process/inspection.rs:325–351` | High. Chromium status echoes configuration, and environment summaries rely on key names. Avoid echoing raw endpoints and credential-bearing values. Preserve the established inspection schema. |
| `rust/crates/aetower-mcp/src/transport.rs:189`, `src/reports/storage/attribution.rs:496,532`, `src/reports/persistence.rs:195`, `src/reports/process/inspection.rs:451` | Medium. Five runtime env reads outside config. Empty socket override differs across languages. Missing HOME can duplicate a system scan as user scope. Centralize configuration, skip unavailable user scope, retain per-invocation ledger overrides used by tests. |
| `macos/Sources/AetowerUI/LocalMcpClientRegistration.swift:103` | Medium. Centralize Swift socket resolution, preserving nonempty overrides and falling back on absent or empty. |
| `macos/Sources/AetowerUI/AppState.swift:1582–1603,6431–6492` | High. Automation commands and names enter diagnostics. OSLog exposes messages even for sensitive events. Mask action values and classify dynamic message and field text as private. |
| `macos/Sources/AetowerUI/ExportController.swift:428–444`, `SettingsStore.swift:578–581,686–694` | High. Redaction failures can pass through raw input. Invalid stored tier and legacy opt-in can select full. Fail closed and use a single privacy default. Preserve explicit full mode and migration for absent tier. |
| `scripts/check-site-config.py:7–9,19–23,34–46` | High. Synthetic metadata, encoded attributes, bracket access, CSS, maps and public-prefixed secret names escaped checks. Expand the deployed-output scan while preserving inert code examples. No actual browser credential confirmed. |
| `infra/release-router/src/worker.js:37–47` | High. Incoming credentials can be relayed to the public download origin. Strip credential headers before forwarding and test bytes, cache semantics and errors. |
| `scripts/store-notary-credentials.sh:4–22`, `docs/distribution.md:70` | High. Password in argv can enter shell history. Document existing interactive entry, hold removal of the optional positional parameter for CLI compatibility. |
| `scripts/release-preflight.sh:6–13,75–88`, `scripts/package-macos.sh:96–101`, `scripts/package-macos-{dmg,pkg}.sh:9–10` | High. Misspelled boolean flags can disable required steps silently. Validate declared 0/1 flags before effects without changing defaults. |
| `scripts/package-macos.sh:99,260–261`, `release-preflight.sh:118` | High. Embedded credentials in the feed URL could ship in the app. Check the URL before publishing. |
| `scripts/publish-homebrew-tap.sh:124,138–139`, `release-candidate.sh:61`, `release.sh:68`, `release-public-preview.sh:176` | Medium. Output includes remote URLs and signing identity. Report presence or failure without values. |
| `macos/Sources/AetowerUI/ExportController.swift:251,277,281,353,383` | High. Supplemental error metadata bypasses content redaction in support bundles. Replace raw diagnostic details in restricted modes. |

Exclusions include release metadata, the public Sparkle key and service URLs, credentials already handled through Keychain, explicit full exports, compile-time Cargo metadata, build scripts and test-only overrides. Gitleaks is already wired at `scripts/ci-local.sh:475,597`. Existing core bool parsing at `config.rs:14–19` handles false. Preserve intentionally optional adapters and existing disabled-by-default telemetry.

### #11 backend · B–D · Diagnostics

The OTLP gate at `scripts/tests/test_diagnostics_privacy.py` rejected engine line 2027 in 0.084 s and passed in 0.085 s. Two new Rust tests failed before remediation. The exporter now requires an HTTP(S) destination with a host before sending, including forced verification. The disabled default and original blank-reset behavior stay intact. Endpoint values, Debug output and URL-bearing errors are masked. The store filters incoming fields before coalescing and persistence, and filters historical records on both read paths. Existing disk contents may still contain previously logged values until rotation. No retroactive file purge. All 100 scoped tests and strict Clippy passed. Review confirmed the original result path, HTTP status, metric counts and field names survive, with no new locks or tasks.

### #11 backend · B–D · MCP

`scripts/tests/test_mcp_config.py` rejected three path reads in 0.082 s and the two HOME reads in 0.180 s after expanding coverage. Final gate passed in 0.106 s. Three config tests, an isolated credential redaction test, formatting, reachability, Apple-target typechecking and strict Clippy passed. Cross-check used the external SQLite switch and did not verify native linkage. Nonempty path bytes, ledger precedence, optional defaults and scan ordering are preserved. Credential recognition in generic process environment values is heuristic. No change to process access rights, RPC shape or launchd writes.

### #11 backend · B–D · Adapters and release tooling

- The adapter guard rejected eight live sites in 0.149 s and passed in 0.083 s. The Chromium disclosure regression went from red to green. All 101 focused Rust tests and strict Clippy passed. Apple-target Rust checks for FFI and core used external C library declarations. They do not prove native linking. Original errors drive retries and direct caller results. Only displayed and retained details changed.
- Release logging tests caught six exposures in 0.081 s. Release preflight and installer controls rejected five and ten invalid settings respectively before remediation tests went green. Eight tests cover documented defaults, overrides, safe feeds and failures. The validator participates in the smoke cache key. Shell syntax passed. No packaging, signing or external account operations were attempted. The check covers known secret parameter names. Public URLs still require human review for arbitrary opaque values.
- The example gate rejected the inline password at `distribution.md:70` in 0.099 s. Two controls now pass in 0.108 s with a fake notary tool. Interactive setup keeps the password outside argv. The optional fourth argument remains for existing callers and carries the original process-list risk.

### #11 frontend · B–D

- Restricted JSON fallback, preference resolution and unfiltered bundle metadata failed before patching in 0.146 s and 0.098 s. Six controls passed in 0.081 s. Invalid stored tiers now fail closed. Explicit full and genuine legacy settings retain their behavior. The same validated capture feeds each support file. Swift 6 parsing, portable Foundation fixture tests and metadata checks passed. AppKit integration awaits macOS.
- Swift logging and configuration checks rejected public messages, raw actions and direct reads in 0.172 s. Four controls pass. Two portable XCTest cases include a formerly failing whitespace-only socket override. Nonblank paths, process arguments and notifications stay intact. The UI logs stable identifiers, safe outcomes and private message text.
- The deployment scan and mocked Pages proxy tests exposed eleven misses and credential forwarding in 0.238 s. Fourteen invalid deployment fixtures are rejected. Thirteen site tests passed including offline packaging. Header filtering preserves validators and response bytes. No live Cloudflare requests. This scan does not identify arbitrary encoded secrets.
- The combined portable suite ran 139 tests with two Darwin skips. Source quality, reachability, feature checks and diff review passed. No new clone fingerprints against `cef430a`. No new async work, hidden failures or public type changes were identified. Native CI remains a separate verification step.

## Wave 2 · #5 · A · Type safety and ingress validation

Baseline `aefd570`. Traced `serde_json::from_*`, narrowing numeric casts, HTTP body framing, `JSONSerialization`, Swift force unwraps and dynamic casts, OAuth decoding, CLI tools and site JSON consumers. All listed defects have high confidence except where noted. Locations use the crate, AetowerUI or scripts directory as context.

| File and line | Defect, risk and proposed fix |
| --- | --- |
| `aetower-core/src/adapters.rs:4255–4367` | High. Independent branches trust the first length even if headers disagree. Chunk length arithmetic precedes bounds checks. Validate framing once per parse and use checked slices within the existing byte budget. |
| `aetower-core/src/adapters.rs:3654–3738` | High. Chromium commands accept arbitrary JSON and conflate protocol errors and missing numeric data with zero. Decode typed responses after matching the command ID. Preserve optional metrics and notifications. |
| `aetower-mcp/src/reports/process/inspection.rs:386,403`, `reports/storage/report.rs:4924` | Medium. Platform-specific integer assumptions prevent native Linux typechecks. Use target-correct conversions with Apple-target regression coverage. |
| `generate-mcp-tools-doc.py:177–202,214–232,319–323,368–389`, `build-site-pages.py:232–250,587–595` | High. CLI inventory, cache entries, examples and FAQ values are used before shape validation. Validate at load and safely embed JSON-LD in HTML. |
| `validate-public-claims.py:464–476,529–550,578–580,624–643` | High. Coercion accepts malformed plist fields and an invalid length can bypass archive size checks. Enforce metadata types and enclosure constraints. |
| `compare-runtime.py:96–97`, `measure-runtime.py:56–75,99–105` | Medium. Unchecked sampler shape and identity can mislabel results. Validate PID, sample count and finite readings. |
| `Chau7AgentLauncher.swift:99–122,159–167,347–371` | High. Foundation bridging accepts booleans as IDs. Fractions truncate and out-of-range values can trap. Validate response IDs and tool results before reporting success. |
| `LocalMcpClientRegistration.swift:345–362,538–550` | High. Invalid existing server dictionaries can be overwritten as empty. Distinguish missing containers from malformed ones before writes. |
| `GitHubOAuthDeviceClient.swift:59–64,81–94`, `GitHubOAuthConnectorView.swift:184–196,259–261` | High. Missing semantic checks on tokens, verification URLs and poll intervals allow invalid navigation or delay overflow. Validate at decode and check backoff arithmetic. |
| `CloudflareOAuthPKCEClient.swift:18–20,144–153`, `CloudflareOAuthConnectorView.swift:353` | High. Unchecked token lifetime conversion and addition can trap. Preserve absent expiry, reject blank tokens and unrepresentable timestamps. |
| `ProcessResponsiveness.swift:86–93` | Low. Pointer unwrap relies on a nonempty allocation. Prefer bounded text decoding. |

Keep generated UniFFI, genuinely heterogeneous Keychain and JSON guard dictionaries, public IDs, existing navigation policy, byte-preserving download relay and exact build stamps. Static URL literals carry no user input. This repository has no TypeScript project, billing or GraphQL layer. The native compiler, Serde, Swift Decodable, Python AST guards and boundary fixtures are applicable.

Additional #5 ingress findings at `aetower-mcp/src/reports/process.rs:242` and `aetower-helper/src/main.rs:218–223` are high risk. The existing PID guard does not exclude values above the platform PID maximum. Reject unrepresentable IDs before any process action. Restrict Darwin-specific argument queries to Darwin and preserve the unavailable path on unsupported hosts. Check the URL consumed at `validate-public-claims.py:713–724` before reachability operations.

`aetower-mcp/src/tools/descriptors.rs:106,115–119` (high) advertises closed schemas but accepts unknown fields and non-object input. Enforce declared argument shapes without changing public schema. `aetower-mcp/src/transport.rs:395–446`, `lib.rs:1374,1394,3095` (high) can classify an error response as a success. Check correlation, version and envelope shape in the receiving client, preserving existing emitted wire results. Preserve JSON-or-string CLI arguments, operator visibility, checked FFI port conversion, history quarantine and nullable legacy storage columns.

`LocalMcpClientRegistration.swift:543,672` also treats undecodable bytes as empty whitespace. High. Preserve malformed files and report invalid encoding instead.

### #5 backend · B–D · HTTP adapter

`time python3 -B -m unittest scripts/tests/test_adapter_framing.py` flagged eight unchecked length and split framing sites in 0.091 s and passed in 0.093 s. Three new Rust cases failed before the patch, including an overflow. One typed framing decision now handles fixed, chunked and close-delimited bodies. Invalid status, conflicting lengths, unsupported transfer encodings and invalid sizes return errors. Tests cover every two-part split of a chunked body, incomplete frames, repeated equivalent lengths and keep-alive completion. Core passed 73 unit and six integration tests plus strict Clippy. Review preserved the byte ceiling and early completion without waiting for EOF, with no new tasks or swallowed read errors.

### #5 backend · B–D · Chromium, native calls and MCP

| Check in `scripts/tests/` | Failing baseline | Verification and scope |
| --- | --- | --- |
| `test_cdp_types.py` | 16 untyped accesses, 0.086 s | Matched CDP responses use command-specific schemas. Absent version-specific counters stay optional. Malformed samples, explicit errors and numeric truncation are rejected. 82 core tests and strict Clippy passed. |
| `test_native_boundaries.py` | Four sites, 0.200 s | PID narrowing is checked on both sides. Darwin-only argument collection reports unavailable elsewhere. Eight helper tests, three CLI tests and Apple-target Rust checks passed. |
| `test_mcp_boundaries.py` | Three paths, 0.111 s | Negative tool and envelope tests now pass. Closed argument sets are checked before dispatch. The client correlates the response ID and inspects existing legacy error results. The server wire layout, optional defaults and visibility are unchanged. |

### #5 tooling · B–D

| Check in `scripts/tests/` | Failing baseline | Verification and scope |
| --- | --- | --- |
| `test_mcp_doc_inputs.py` | Four raw loads, 0.321 s | Five parser and four budget tests passed. Compared 35 pages. Only two less-than signs in embedded JSON-LD now use JSON escapes. |
| `test_public_claims.py` | Invalid field coercion, length, URL and stale outbound-default check at `validate-public-claims.py:277`, 0.195 s | Five fixtures and the isolated validator passed. The previous text check for legacy export fallback was stale after #11. The updated check covers three invalid resolver variants. Local archives are measured, relative Sparkle filenames resolve against the feed. Real artifacts and public network checks skipped. |
| `test_compare_runtime.py` | Raw sampler load, 0.184 s | Seven comparator and four measurement tests passed. Require the child PID, finite counters, consistent times, samples and summaries. Preserve completion status and cleanup. Native libproc skipped. |

### #5 frontend · B–D

- `test_chau7_response.py` caught unchecked reply conversion in 0.127 s. Exact numeric and compatible string IDs are accepted. Wrong types and invalid counts are rejected. Notifications and older text results remain supported.
- `test_mcp_registration.py` caught destructive container defaults in 0.138 s. Existing files are unchanged on invalid UTF-8, nested nulls or type mismatches.
- `test_github_device.py` and `test_cloudflare_expiry.py` rejected unsafe device navigation and lifetime arithmetic in 0.081 and 0.074 s. Nonblank credentials, checked intervals and optional expiry are covered. Simplified an equivalent disconnect button to avoid a duplicate block in the touched view.
- `test_swift_narrowing.py` flagged the live pointer unwrap in 0.286 s, passed in 0.408 s, and rejects synthetic dynamic URLs, casts and forced try expressions. A portable XCTest verified bounded, terminated UTF-8 decoding. Unusable paths skip the observation to avoid mistaken process identity.
- All new gates passed. Nineteen additional portable SwiftPM tests passed with Glibc and FoundationNetworking substitutions. Apple Security and CryptoKit generation and SwiftUI were not exercised on Linux. The full portable script suite ran 174 tests with two Darwin skips. Quality, reachability and dependency checks passed. The clone comparison found no new fingerprints. Review preserved public schema, file formats, valid CLI inputs, cancellation paths and error propagation.

### #5 workspace verification and follow-up

The Rust workspace excluding MCP passed 244 tests with seven ignored. MCP's 286 tests ran separately. An absolute scratch path under an unrelated parent `.git` and then relative fixture paths produced conflicting repository expectations. A fresh absolute path via `/proc/self/cwd` in the same scratch area resolved those fixture cases. An independent intermittent failure at `reports/storage/tests/mod.rs:7187` then observed persisted status "running" after in-memory completion. A single-test rerun failed once and passed four times. Carry this evidence to the state and concurrency audits (#1, #8). Do not loosen the assertion. This is an open reliability finding, independent of the boundary controls.

## Wave 2 · #12 · A · Redundant defenses

Baseline `8d70320`. Searched for repeated `.max()`, `unwrap_or`, redundant boolean comparisons, optional chains and post-parse defaults. Followed constructors to their consumers.

| Location | Finding, confidence, risk and proposed fix |
| --- | --- |
| `aetower-core/src/engine.rs:2032–2089` | High confidence, medium risk. The same five cadence settings are clamped for storage and recomputed for the diagnostic. Construct the private policy once, publish its exact values, retain existing minima and ordering. |
| `aetower-core/src/config.rs:39`, `engine.rs:1544,2026,2567` | High confidence, low risk. OTLP interval limits repeat in both entry points, worker and log. Share the clamp at configuration entry, then consume the validated value. Preserve disabled defaults and lock scopes. |
| `engine.rs:101,2241` | High confidence, low risk. A fixed positive helper bucket is clamped at use. Check positivity at compile time. |
| `scripts/validate-public-claims.py:554–563,591,593` | High confidence, low risk. After required archive URL validation in `check-release-config.py:43–53`, the consumer retests presence and prints a missing fallback. Require the actual signature separately and parse length once. |

Keep Docker's genuinely optional counters, raw CLI tool dictionaries and legacy rows, optional feed configuration, expected release metadata, the trade-off for host memory pressure and conditional UI placeholders. The public runtime settings and OtlpConfig schemas must stay unchanged.

`macos/Sources/AetowerUI/RepositoryGitHubProviderClient.swift:37,51,285,315–318,354–355` (high confidence, low risk). Whitespace-only credentials pass through two entry points and are rechecked on every request and again for failure classification. Normalize once at either entry. Keep guest requests, branch/ref guards on provider data, Keychain and Cloudflare's optional endpoints.

- `aetower-mcp/src/tools/process.rs:121–124`, `reports/process.rs:97–105`, `reports/process/sampling.rs:242,266–270` (high confidence, low risk). Duration and stack limits are applied at three depths. Route both dispatch and public JSON entry through a private limits type. Preserve the request schema, PID checks and separate profiling bounds.
- `ExportController.swift:465,516,571` (high confidence, medium risk). Sensitive keys are classified twice on some paths. Separate classification from string pattern checks and compare all three tiers. Hold repeated repository root normalization in `SettingsStore.swift:460–467,613,619,838,965` because trailing spaces and slashes can change a second pass. These checks are not equivalent.

#5 follow-up verification completed with all 286 isolated MCP tests passing in 58.91 s and 244 other Rust tests passing. The intermittent status race remains scheduled for #1 and #8.

### #12 backend · B–D · Runtime policy

The `test_cadence.py` gate rejected 12 repeated or misplaced floors in 0.115 s, then passed in 0.108 s. A private settings conversion now captures one cadence policy for both the engine and diagnostic. Startup and overrides share one OTLP interval floor. The static helper bucket must be positive at compile time. All 83 core tests and strict Clippy passed, including expected diagnostic values for minimum, uneven and maximum settings. Diff review confirmed the state guard is released before diagnostic work, with the original 500 ms, 5 s and dependent lower bounds preserved.

### #12 sampling, release and frontend · B–D

| Gate | Before and after | Checks and review |
| --- | --- | --- |
| `test_process_sample_limits.py` | Six checks in four scopes rejected in 0.100 s, clean in 0.080 s | Both paths construct private limits. Two new tests, socket vs JSON protected PID checks, Apple-target Rust Clippy and all 288 isolated MCP tests passed. No change to native commands, bounds or request layout. |
| `test_public_claims.py` | Three redundant expressions in 0.213 s, clean in 0.309 s | Frozen parsed archive metadata, positive lengths parsed once, missing signatures still reported. Fifteen focused tests and offline validator passed. |
| `test_github_credentials.py` | Duplicate checks failed in 0.116 s, clean in 0.252 s | Four portable Swift tests preserve trimmed GET and POST, guest behavior and the 404 distinction. |
| `test_export_privacy.py` | Reclassification failed in 0.158 s, clean in 0.169 s | Static controls and four portable tests passed. Compared 780 outputs to `8d70320` across 20 keys, 13 inputs and all three privacy tiers. All byte-identical. |

Combined portable scripts ran 187 tests with two Darwin skips. Quality and reachability passed. Rust clone fingerprints fell from 265 to 264, Swift stayed at 55. Diff review preserved guest access, ingress errors and schemas. No new lock or task lifetime changes. Native macOS behavior remains subject to Actions.

## Wave 2 · #14 · A · Layer design review

Baseline `46a0b83`. Inspected the Cargo graph, SwiftPM manifest, internal imports, process dispatch, DTO mapping and `Process`, `KeychainHelper`, SQL, URLSession, JSON and AppState references. Native module cycles and same-target file coupling are separate checks. The existing Cargo test found 22 workspace crates, 44 internal edges and no cycles. SwiftPM has an acyclic target graph. Its current view gate passed in 0.143 s despite direct process launches.

| Location | Risk and approved target direction |
| --- | --- |
| `aetower-mcp/src/reports/process.rs:54–115,320–330`, `src/lib.rs:1418,1443,4232`, `src/tools/process.rs:37,57,77,89,106,126,264` | High confidence, medium risk. Seven report branches build tool envelopes and then extract error text again. Frontier review approved returning plain `Result<Value, String>` after one serialization. The MCP boundary owns response/error mapping, compact byte ceiling and inline text. No query or transport dependency in reports. Keep internal request matching and original operator checks. |
| `scripts/tests/test_rust_layers.py:7–41`, `macos/Package.swift:28–75`, `scripts/tests/test_ui_layers.py:9–19` | High confidence, low risk. Existing tests omit much of the internal dependency direction and Swift target graph. Enforce domain, infrastructure, composition and binding direction, plus cycles, with synthetic negative controls. Preserve designated CLI, FFI mapping, app bootstrap and generated targets. |
| `Chau7AgentLauncher.swift:87,185`, `Chau7ToolResult.swift:75,89,99` | High confidence, low risk. The Foundation decoder references errors declared with the Darwin launcher. Extract the shared error so launcher depends on reply and both depend on the error. |
| `MonitorListCore.swift:187–343`, `MonitorRowViews.swift:23–334` | High confidence, medium risk. List caches construct view-owned models. Move row data and sections into a model module within the same target. Views depend on row models, row models on core list types. Preserve equality, caching and actor isolation. |
| `SnapshotSlices.swift:196–242`, `AppState.swift:395–398` | High confidence, low risk. A view modifier couples snapshot payloads back to their owner. Separate demand tracking from data. Preserve mount and unmount timing. |
| `StorageScanController.swift:5,30,38,167`, `AppState.swift:27–36,119–193,655,869,4815–4865` | High confidence, medium risk. Controller and store depend on each other. Use a class-bound main-actor sink with publish job, failure and prepared-result callbacks. Keep references weak and move decoding and prepared data out of the store. |
| `StorageView.swift:11340–11373` | High confidence, medium risk. View creates comparison and Quick Look processes. Use a narrow path-based adapter with injectable execution. Preserve operator arguments, tilde expansion, disabled paths, copy and reveal fallbacks. |
| `SettingsView.swift:536,2200,2265,2663` | High confidence, medium risk. View names the account and directly selects credential operations. Move account selection into the credential adapter. Preserve explicit save, load and cleared-key behavior. |

No direct SQL or third-party calls in MCP dispatch or FFI handlers. Keep the framework-neutral domain modules, generated bindings, legacy DTO conversion, top-level compositions, native presentation actions, typed OAuth clients and the Worker that intentionally proxies a public file. Static HTML has no application module graph. Source cycles below refer to dependencies, not runtime retain cycles.

### #14 planning decision and backend · B–D

Frontier review approved the seven-branch report split and four Swift file dependency splits before implementation. Keep the two demand modifier overloads public and use a main-actor class-bound weak sink for storage. The existing app composition and presenter callbacks stay at their current boundary. Also identified a longer AppState → RepositorySummaryModel → SnapshotSlices → AppState dependency addressed by the same modifier split.

`test_rust_layers.py` rejected seven envelope calls, seven extractions and the extractor in 0.207 s, and passed in 0.204 s. Five focused MCP tests and nine boundary tests passed. A single structured conversion feeds the shared byte ceiling and text formatter. Review checked the hidden-tool message, invalid argument code, normal report shape and explicit tool failures. No changes to approval order, actor or thread ownership. Apple-target strict Rust Clippy passed for MCP. The previous #12 candidate also passed workspace-wide Apple-target Clippy with external C link declarations.

### #14 layer gates, native UI and verification · B–D

- `check-crate-layers.py` validated the live graph in 0.040 s and rejected a synthetic reputation → MCP edge in 0.050 s. Includes inherited aliases and platform build dependencies. All 291 isolated MCP tests passed. `check-swift-targets.py` agreed with SwiftPM's dump, rejected a synthetic UI → bindings edge in 0.057 s and passed in 0.109 s. Both now run before the CI build. The Swift screen covers the manifest's literal target syntax only.
- `test_swift_cycles.py` rejected the four dependency groups in 0.083, 0.119, 0.093 and 0.199 s. All scanned files passed after the splits. The gate approximates edges by visible type name. It cannot infer every extension or closure dependency. Six moved declaration blocks matched baseline bytes. Three Chau7 tests and five portable storage tests passed, including weak sink release, main-actor callbacks and decode failure. Bridge and persistence stand-ins were used in the latter.
- `test_settings_credentials.py` rejected four view sites in 0.098 s and passed in 0.122 s. Six portable credential tests passed with an in-memory store. No real Keychain reads. `test_storage_actions.py` rejected process creation in 0.143 s and a suppressed error in 0.131 s. The gate passed in 0.099 s. Six Swift 6 XCTest cases passed for argument construction, comparison fallback and Quick Look. AppKit now presents launch errors. Native tool launches remain untested.
- Combined script suite ran 201 tests with two Darwin skips. Quality, reachability and clone checks passed. Rust fingerprints fell from 264 to 263. Swift remained at 55. Review preserved public view methods, actor isolation, demand timing, process arguments and wire responses. The raw byte Worker needs no feature-module refactor.

## Wave 3 · #1 · A · State transitions

Baseline `5d9ca57`. Traced job timestamps, `status` assignments, persisted progress, `is/has` lifecycle flags, Swift `@State`, cancellation and completion handlers. High confidence, high impact. Frontier review requires explicit ownership of both accepted events and late completions.

| Location | Invalid state or ordering | Approved transition design |
| --- | --- | --- |
| `aetower-mcp/src/reports/storage/jobs.rs:165–194,353–382,601–709,773–776`, `state_store.rs:112–128`, `tests/mod.rs:7187` | Memory exposes terminal status before SQLite finishes. An older progress snapshot can overwrite the durable terminal row. Both could explain the observed failure. | Retain existing typed rejection and 42-cell matrix. Order initial, progress and terminal writes per job. Publish terminal results after the persistence attempt. Preserve the last successful persistence time on real I/O failure. |
| `GitHubOAuthConnectorView.swift:15–19,69,106–109,148–150,198–219`, `CloudflareOAuthConnectorView.swift:20–23,86–106,124–128,229–251,264–284,330–386` | Denied or expired codes remain visible. Cancellation or disconnect can be followed by obsolete credentials or session cleanup. | Idle or finished → working(attempt, step). Request device code → waiting(code, URL) → waiting or terminal. Browser opening → exchange → terminal. Registration and disconnect → terminal. Failure valid from any working step. Validation errors allowed at rest. Invalidate before cancel and ignore stale callbacks. Show code only while waiting. |
| `AppState.swift:320–332,953–956,1542–1577,5249–5435,5471–5504` | Two loading flags and separate error allow prior failures during retry and a stale page after successful clear. Range can advance before data commits. | Idle or settled → refresh(id) or older(id). Refresh supersedes any load. Only current results → settled(status, warning or error). Hide, stop and successful clear invalidate before cancellation. Gate publication inside the main actor. Keep independent diff ownership and partial results. |
| `StorageScanController.swift:55–76,90–127,156–194`, `AppState.swift:4730–4784`, `ProjectsView.swift:130–163,205–260,686–728` | Detached responses and independent provider instances can compete for the same resource. | Track cross-request and cross-instance arbitration in #8. Preserve real cancellation results, prior valid data and the existing job identity. |

Backend table uses queued, running, paused-queued and paused as active states. Work maps them respectively to running, running, paused and paused. Pause maps queued/running to paused-queued/paused. Resume reverses pause. Finish maps running or paused to complete. Any active job can fail or cancel. All other events are rejected internally and existing idempotent public commands return the unchanged response. Paused states share a wire name. Keep independent feature settings, native controls, serialized result and resume indicators, unrelated Chau7 flags, guest credentials and intentional optional identity lookup. No server webhooks or client wizard were found.

### #1 additional planner decisions

Use a per-job writer for staging, SQLite and final publication. Keep the public state and progress mutexes out of SQLite. The caller can still read the previous accepted state. A terminal row must reject a stale active update even with equal timestamps. `jobs.rs:836–869` can attempt a rejected Work after cancellation when the volume is free. Skip the report and release the volume slot. Do not start index work at `report.rs:446–466` for rejected work.

Address storage UI terminal regressions in #1. One scan owner handles start, poll and controls. A ticket plus job ID owns starting → queued/running/paused → finalizing → prepared, or terminal failure/cancel. Allow immediate terminal start. A late cancellation can receive a completed result and must not suppress the sole result fetch. Treat timestamps as hints, never as the sole authority for terminal events. Concurrent command serialization and multi-instance OAuth ownership remain #8.

### #1 · B–D · Rust scan lifecycle

- `scripts/tests/test_scan_states.py` flagged three hazards in 0.151 s and passed in 0.173 s. Writers stage under a job-local lock. Readers see the previous state during the SQLite attempt without holding the progress lock. A stale write cannot replace a durable terminal row. Failures still allow in-memory completion, leave the last successful timestamp intact and log only the job ID and status.
- Verified all 42 state/event pairs, the unchanged completion and cancellation assertions, rejected late updates, failed persistence and a deliberately stalled terminal write. Six focused tests passed, including 32 consecutive repeats of the stalled writer case. All 294 Linux MCP tests passed twice. Apple-target type checks and strict Clippy passed with external native link declarations. Reviewed lock order, worker volume release, result handling and the existing status/response schema.

### #1 · B–D · Swift lifecycle

- History gate flagged 22 writes in 0.125 s. A teardown check caught stale scan activity at `AppState.swift:988` in 0.107 s. History now commits ranges with snapshots, owns page and refresh results by request ID and invalidates on clear, hide or stop. Stop resets the scan watchdog and transient job. Two phase tests and three isolated request tests with a substitute bridge passed. Linux typechecked the extracted observable harness but required omitting observation for linking.
- Both OAuth views failed the gate in 0.202 s. Device, browser, registration and disconnect steps now discard late results and clear expired codes. Five phase tests and four simulated callback cases passed using Swift 6 with fake browser, credential and network dependencies. Local clear precedes remote revocation of the captured token. Failed Keychain operations are reviewed in #7.
- The scan gate rejected the old poll loop and cancellation path in 0.088 s and a synthetic cancellation regression in 0.077 s. One run owns the poll task and command tickets. Six Swift tests and two controller scenarios with substitute services passed, including cancellation losing to completion. Reviewed immediate terminal replies, poll throttling, stale tickets and exactly one result fetch. Ordered controls preserve the latest requested action.
- Ten UI gate tests passed together in 0.194 s. All UI files parsed. Diff review preserved public getters, command and status names, and backend error reporting. Native macOS runtime coverage remains pending.

The combined script suite ran 212 tests with two Darwin skips. Local reachability and duplication checks passed.

## Wave 3 · #7 · A · Error handling

Baseline `e327a1f`. Inspected discarded SQL and I/O results, Swift optional writes, catches, promise rejection and CLI exception paths. Treat failed mutations as observable outcomes. Preserve optional discovery probes, clock timeouts that resume polling, absent rows and best-effort cleanup after a reported error.

| Location | Defect and risk | Proposed fix |
| --- | --- | --- |
| `aetower-mcp/src/reports/storage/state_store.rs:2175–2233,2266–2302,3388,3450` | SQL failures become zero inserts or disappear. Native and per-event cursors can skip unrecorded events. | Check dirty writes, gaps and cursors together in a transaction. Report sanitized failure through the existing partial-result path. |
| Same file `:2414–2436,2478–2530,2821–2828,2845–2883,7753–7770` | Volatile and pressure compaction can clean children after parent enqueue fails, losing pending work. | Reject failed reads, updates and commits, roll back each compaction and exercise aborting SQLite triggers. |
| `infra/release-router/src/worker.js:32–35,54–59,65–71` | Origin failure has no diagnostic. Cache read, write and re-match errors escape the release handler. | Record only the operation, preserve the origin 502, fall back to the existing uncached response if the optional cache fails. Test exact bytes and redaction. |
| `StorageCleanupPersistence.swift:22–43,76–90,100–136`, `StorageView.swift:10146,10786,10868,10900–10940,11067` | Unreadable records can be mistaken for an empty list. Write errors silently lose undo tracking. Duplicate records can trap. Audit append can overwrite history when opening fails. | Keep unparseable records intact, distinguish missing data and failed writes, preserve in-session undo and surface a tracking warning without misreporting file moves. |

### #7 · A · Native credential and settings boundaries

- `KeychainHelper.swift:31–39,52–57` deletes before replacement and conflates absence with a read failure. `ProviderAuthModels.swift:257–267,314–370` can mix token generations or erase metadata despite a failed deletion. Update in place and distinguish missing items, failed reads, partial writes and retryable clears. Keep existing public signatures.
- `GitHubOAuthConnectorView.swift:234–241`, `CloudflareOAuthConnectorView.swift:397–413`, `ProjectsView.swift:693–730` can announce disconnect without local deletion or delete a new token after a failed revoke. Check local success first. Revoke the captured token only and separate remote errors from local state.
- `SettingsView.swift:1509–1512,2021–2042,2197–2207,2235–2258`, `SettingsStore.swift:912–913`, `AppState.swift:1528–1532,1552–1556` can announce save/reset or send test telemetry despite failed writes or purges. Keep drafts dirty, show an actionable error and gate subsequent actions on success. Isolate real Keychain access in `SettingsStoreTests.swift:43,308–315`.
- `RepositoryProjectModels.swift:817–820,848–853` ignores a failed corrupt-record backup and then loads an empty view. Protect the original from subsequent writes until recovery succeeds. Optional profile lookup and absent browser integrations remain optional.

### #7 · B–D · Release router

The gate rejected the missing diagnostic and failed the offline contract test in 0.316 s. Six tests passed in 0.358 s after the change. Lookup, cache insertion and cold revalidation failures now log an operation name only and return a marked, byte-identical uncached origin body. A failed origin still yields its original no-store 502. Verified 206, 304, HEAD, forwarded headers, body bytes, diagnostic redaction, syntax and the working-tree guard. No deployment or live cache tests.

### #7 · A · History writer follow-up

`rust/crates/aetower-persistence/src/lib.rs:2166–2169` discards every result from an unconditional ALTER. A duplicate column is expected on normal open, but a failed migration on an old store then appears to succeed. High confidence, high impact. Check actual schema presence and propagate failure unless a concurrent upgrader established the same column. Exercise idempotent opens and an injected SQL error. `:1793` also discards a failed final flush. Preserve best-effort shutdown and report a fixed, non-private diagnostic. Closed reply channels have no remaining receiver. Scan-state pruning in `state_store.rs:202,211` is tracked with the cache retention policy in #15.

### #7 · B–D · Rust write and migration failures

- `test_worker_failures.py` found 17 unchecked queue operations in 0.109 s and passed in 0.127 s. Event batches and each compaction now have checked SQLite transactions. Polling precedes the transaction and memo invalidation follows commit. Seven injected SQLite aborts verified replay, child retention and redaction. Fifteen targeted and all 296 Linux MCP tests passed. Native events used injected batches.
- `test_history_errors.py` rejected discarded migration and shutdown results in 0.120 s. Green in 0.073 s. Open checks the existing format column, takes an immediate write lock only for legacy stores and rechecks under that lock. Dropping a history store emits a fixed diagnostic on a failed final barrier and still shuts down. Reviewed failure propagation, existing column defaults and stale-read handling. Persistence tests went from 31 to 32 passing, including read-only failure and idempotent reopen. Apple-target strict Clippy and formatting passed.

### #7 · B–D · Swift project, credential and Trash writes

- `test_project_recovery.py` detected three discarded I/O results plus a missing save guard in 0.111 s. Green in 0.082 s. Eleven Swift tests passed with actual temporary files, including a failed backup rename and future versions. A missing file is a first launch. A failed open or backup disables saving for that session and warns on subsequent in-memory edits. Preserved v1 and legacy array reads.
- `test_credential_failures.py` rejected deletion before replacement in 0.079 s and passed in 0.181 s. Eleven Swift tests used a Security substitute and an isolated credential store. Public wrappers remain compatible. The checked path writes metadata only after success, attempts rollback on partial updates and invalidates OAuth metadata if rollback also fails. Multiple Keychain items have no shared transaction.
- `test_disconnect_failures.py` rejected three views in 0.154 s and passed in 0.190 s. Simulated Keychain errors, retry, replacement during a blocked revoke and remote rejection. Checked local deletion precedes revocation of the captured token. No live token or request.
- `test_cleanup_persistence.py` found nine issues in 0.125 s. A synthetic replacement write failed in 0.109 s and three clean gates passed in 0.077 s. Six Swift 6 tests cover failed audit open, concurrent creation, damaged and duplicate records, retry and merge, and delayed removal against a replacement. Review preserved NDJSON and JSON formats and separates Finder outcomes from tracking errors. No Finder or live user files used.

### #7 · D · Settings and combined verification

The settings gate failed in 0.114 s and passed six cases in 0.175 s. The public reset and clear interfaces delegate to checked paths. Failed writes leave the draft pending and block test telemetry. Partial resets identify failed categories. Independent secret writes can still succeed in part. Thirty-two portable Swift cases passed using fake platform services and extracted view methods. The Linux Observation harness allowed unresolved shared-library symbols at link time. Native integration remains unverified.

Together the 28 focused checks ran in 0.323 s. The script suite ran 230 tests with two Darwin skips. The remaining Rust workspace passed 246 tests. UI sources and tests parsed, graph and reachability passed, strict Apple-target Clippy passed, and the diff review found no new clone fingerprints. Backend fingerprints stayed at 263. Frontend fingerprints fell from 55 to 53. External response shapes, callback semantics, URLs and persisted fields were preserved.

## Wave 3 · #8 · A · Concurrent request ownership

Baseline `89df962`. Inspected lock boundaries, insert/update pairs, async bridge starts, active task dictionaries, provider snapshots and caches. High impact where competing calls can start duplicate mutations or publish old data. Exclude append-only telemetry, purely synchronous UI state and already guarded page fetches (`AppState.swift:4300–4351` uses cancellation and a run ID). No payment, replicated cron, multi-tenant HTTP or webhook writes were identified.

### Backend design · frontier reviewed

`aetower-mcp/src/reports/storage/jobs.rs:777–794,866–873` checks the active registry before loading durable state, then inserts without rechecking. High confidence. Two concurrent starts can return two different jobs for the same signature. Retain the fast lookup. Recheck active status and insert atomically under one registry guard. Only the winner persists and spawns with the same manager. Load, SQLite writes, response construction and thread start stay outside the registry lock. Active and paused equivalents coalesce, terminal equivalents restart, unrelated signatures remain independent. Test ten synchronized callers with the worker blocked and verify one owner.

### #8 · A · Additional candidates

| Location | High-confidence risk | Proposed ownership rule |
| --- | --- | --- |
| `storage/state_store.rs:3150–3234,3268,3363–3380,6681–6691`, `incremental.rs:117–123,178,219,345` | Expired worker can finish a new lease. Enqueue or progress can overwrite another claimant. | Preserve active leases and check the existing attempt and lease identity at every terminal write, including the dirty worker. |
| `storage/state_store.rs:2132,2702–2716,2771`, `report.rs:612`, `incremental.rs:329,337` | A scan clears or defers newer dirty and gap records by path alone. | Bind cleanup to records observed before the walk, including descendants. A concurrent change stays pending. |
| `StorageScanController.swift:146–180,214–228,272–282`, `StorageHygieneDecodePipeline.swift:53–67` | Stop during synchronous start can strand a worker. Cancellation during decode can still write an old cache. | Order start handoff and publication, avoid cancelling another caller’s coalesced job and keep synchronous I/O off MainActor. |
| `OAuthConnectorPhase.swift:59–80`, `ProjectsView.swift:141,163,249,264,665–744`, `SettingsView.swift:1424,1450,2192–2244`, `SettingsStore.swift:921–923`, GitHub connector `:131,208–224`, Cloudflare connector `:182,239–256,281–307,367–385` | Several instances can replace a new credential or client ID with a late callback. A stale manual draft can undo a disconnect. | Provider-specific actor ownership and credential revisions, checked immediately before effects. Invalidate on reset and disconnect. Reject stale modified drafts and skip unchanged credentials. |
| `AppState.swift:989–992,3703–3710,3956–3989,4021–4069,4082–4129,4165–4223` | Repeated reruns or redeploys send duplicate requests. A read can publish after a relink, account change or stop. | Guard by project, link identity, revision and request. Claim a mutation synchronously before dispatch. Release the matching claim on completion. No assumptions about remote idempotency. |

### #8 · A · Reviewed claim and provider designs

Frontier review approved B2 with a write-locked selection or one UPDATE RETURNING, then compare job ID, running state, attempt, lease identity and unexpired deadline on every finish. A stale completion must affect zero rows and be rejected. A single terminal write accounts for remaining work and budget. Enqueue preserves running claims and retry deadlines. Recheck dirty work at settlement inside a transaction. Test two handles, expiry/reclaim, both stale outcomes and late arrivals.

Swift A–C approved. Use separate owner and revision per provider on MainActor. Invalidate previous attempts on takeover and check all bindings. Validate touched draft revisions before the first write. Advance per-provider baselines after each successful write. Invalidate reads on relink, even if the original link is restored. Check project and provider identities on dispatch and settlement. Keep one POST in flight per remote target and action until its own settlement. Verify ten duplicate attempts, provider independence, reverse completion, relinking and stop.

### #8 · A · Reviewed scan handoff and event revision

Order startup acknowledgements per controller. Accept on MainActor before callbacks. Dispose unaccepted active starts off actor only for an originating call. Retain the startup tail through stop and queue one early cancellation without suppressing a terminal result. Decode independently. Serialize cache and baseline commit pairs with an actor and check cancellation again at commit entry. An accepted synchronous commit may finish, but cannot overtake the replacement.

For B3 add internal, backward-compatible revision fields on dirty and gap rows, with existing records starting at zero. Maintain one monotonic revision in `storage_index_meta` on queue mutations. A scan captures a cutoff before walking. Final cleanup and deferral only affect rows at or below it. A size measurement alone must not unconditionally acknowledge a subtree. This avoids dependence on clock order even when events have identical or backdated timestamps. Keep all existing column names, data and wire contracts.

### #8 · B–D · Atomic scan reservation

`test_scan_states.py` rejected a separated check and insert in 0.223 s and passed in 0.183 s. The same guard protects the second lookup and reservation. Only the winner persists and spawns. Review confirmed no registry lock during SQLite, spawning or response construction. Eight targeted tests and all 298 MCP tests passed. Both ten-way races passed ten successive repeats, exercising private candidates and real JSON submission under a held volume slot with cancel, join and restart. Strict Apple-target Clippy and reachability passed.

### #8 · B–D · Measurement worker leases

The five checks in `test_measurement_leases.py` found four hazards in 0.111 s and passed in 0.084 s. Claim reserves the SQLite writer before selection. Both settlement paths require the current unexpired attempt. Incremental completion rechecks work under its writer lock and settles once. Ten concurrent connections produced one winner in ten repeated trials. Seven focused tests cover expiry, reclaim, early retry, both stale outcomes, late events and absence of resurrection. Reviewed affected-row checks and lock lifetimes. All 300 MCP tests passed before consolidating the four repeated SQL counters identified by jscpd. All three job tests passed again after consolidation. No new public fields.

### #8 · B–D · Queue revisions and native ownership

- The three unguarded SQL writes and missing capture failed `test_dirty_revision.py` in 0.108 s. Green in 0.078 s. SQLite triggers assign revisions within the event transaction on new and updated dirty and gap rows, including writes through a second connection. The cutoff is captured before reading the work list, so an intervening compaction can leave extra work for a later pass. A missing counter cannot authorize cleanup. Verified upgrade from populated tables, re-open, rollback, equal-time replacement, late child with an earlier timestamp, unresolved gap and Unicode subtree matching. Existing column names and the schema version stay unchanged. Older clients receive the triggers but their own cleanup logic lacks the cutoff.
- The storage UI gate rejected both stale commits and unguarded startup in 0.101 s. Six combined checks passed in 0.083 s. Twelve portable Swift cases and 30 rounds of the ten scan tests passed. Removing either the coalesced-job check or cancelled-writer guard broke its fixture. Actors serialize writes within this process. This does not make two files crash-atomic.
- Cross-window credential checks failed in 0.133 s then passed in 0.082 s. Eight portable tests included ten competing commits. Both views observe the initial and later revisions in one SwiftUI modifier after clone review. Draft checks failed in 0.101 s then passed in 0.125 s. Thirty-six portable checks covered independent edits, unchanged OAuth, stale edits, ten competing drafts, reset and recovery from partial writes. Platform services were simulated.
- `test_provider_ownership.py` rejected six hazards in 0.090 s and passed in 0.276 s. Twelve portable cases covered reverse completion, stop, relink, changed credentials and ten requests per provider. The POST reservation lives within the production AppState until the transport returns. No cross-process or remote guarantee. Recheck persisted provider data on account changes in #15.
- Thirty targeted gate cases ran together in 0.279 s and the script suite ran 249 with two Darwin skips. Swift UI and test sources parsed. Apple-target strict Clippy and reachability passed. Clone review consolidated SQL settlement and the shared credential observation path. Rust fingerprints 263 → 262, Swift 53 → 53.

Final combined Rust verification passed 302 of 302 MCP tests. Thirteen Swift provider cases with real client code and mock transports produced exactly one POST per provider from ten duplicate clicks, ignored a stale 403 and surfaced a current 403. No real credentials or remote mutations were used.

## Wave 3 · #9 · A · Business-rule duplication and drift

Baseline `70596c8`. Compared jscpd fragments at 60 tokens with call sites and domain tests, including non-identical predicates, summary filters, safety checks, authorizations, path boundaries and display units. Full Rust sources including tests show 262 fingerprints and 3.64% duplicated lines. Swift UI shows 53 and 1.00%. Current CI blocks added fingerprints and runs a 2% check on added lines. A passing diff alone does not establish a whole-source 2% grade.

| Location | Concrete drift or maintenance risk | Target |
| --- | --- | --- |
| `storage/state_store.rs:6510–6554,6948–7000,1586–1626,6721`, `report.rs:1814–1849` | High. Two SQL aggregations both count 100 bytes of rebuildable/review as 200, can call system data safe and omit risky/risky entirely. | Approved one classification expression, protected category first, safe only when not truncated, then maybe, else review. Test disjoint sums and refresh existing materializations. |
| `StorageView.swift:1884,1914,2248–2251,9742–9751,10205,10749`, `StorageReclaimPolicy.swift:434–451` | High. Direct action skips tier and hardlink conditions. A local copy omits cloud and protected-path exclusions. | Approved shared predicates for reviewed versus one-click actions with separate view-level file and privilege checks. No wider destructive eligibility. |
| `storage/attribution.rs:287–361`, `cleanup.rs:179–220`, `mod.rs:322–334` | High. Duplicate writer-prefix code can collapse a root-only record to an empty prefix matching all absolute paths. | Share nonempty boundary and overlap rules, retaining directional versus symmetric checks and exact repository matching where required. |
| `DiagnosticsView.swift:1349–1350,1626–1633`, `StorageHygieneModels.swift:3` | High. File-size formatting can overflow signed conversion or abs on the minimum signed integer. | Clamp byte counts and use unsigned magnitude, keeping file and binary units separate. |
| `AIAgentsView.swift:116,1417`, `TimelineView.swift:400–412` | Medium. Repeated elapsed-time thresholds can diverge. | Share event-age policy and preserve distinct older-date presentation. Leave calendar ages, seconds and 90-second scorecard cutoffs separate. |

### #9 · A · Additional policy and SQL candidates

- High confidence. `storage/state_store.rs:886–1074,1094–1282` repeats 27 non-metadata table and index declarations, with different existence guards. Frontier reviewed one idempotent install after the existing version check and selective invalidation. Retain all additive migrations and the version constant.
- `tools/repository.rs:47`, `tools/storage.rs:60,146,324,333` repeat JSON parsing with different error codes and common options. Approved one parser in `tools/mod.rs` with caller-specific codes, storage augmentation before a single envelope, and shared scan options only where defaults match. Descriptor visibility remains authoritative.
- `reports/process/memory.rs:10–16`, `sampling.rs:20–26,88–98,179–184`, `process_tree.rs:11–15` repeatedly resolve an entity. Wakeup can mix display data from one snapshot with PIDs and time from another. Use a single borrowed resolver and profile inputs from the same observation. Preserve distinct missing-PID errors and limits.
- `MainListView.swift:1551`, `ProcessActionController.swift:128–180`, `ProcessOperatorPanel.swift:1049–1086` differ on preflight validation. A partial quick preview can look successful. Check the same action, PID, ID, dry run, complete and stable identity set in both paths. Preserve the independent backend checks at `reports/process/process_action.rs:110–136,368–429,1044–1107`. Tests use simulated operations only.
- Exclude `aetower-history/src/lib.rs:700` and other independent before/after test oracles. Keep SDK and wire declarations stable. Incidental visual wrappers and unrelated queries with genuinely different predicates are not domain duplicates.

### #9 · A · API and source boundaries

- `ProjectsView.swift:861–895`, `RepositoryView.swift:4734–4753` share a substring host match. An unrelated remote containing github.com in a path or suffix can be misclassified. High confidence. Use the reviewed exact host rule for normalized keys, URLs and SCP syntax. Preserve explicit project links and the existing owner and repository format.
- `StorageView.swift:9263,9471,9482`, `RepositoryView.swift:3912`, `RepositorySummaryModel.swift:528–531` repeat signed conversions with possible overflow. Preserve the source precedence and clamp at representation boundaries.
- Authored production baseline measured separately with jscpd 5.5.0 excluding Rust test files and test modules. Rust alone 1,966 duplicated lines (2.59%), mixed native production 2,683 (1.82%). Full native with Rust tests 4,375 (2.54%). Target strict 2% for **each** authored production language, and retain all current new-clone comparisons including test code. Vendor-generated bindings and independent test oracles are outside production policy.

### #9 · A · Rust core

- `aetower-core/src/engine.rs:1232–1270,1335–1373,1454–1492` repeats diagnostics fields. Medium drift risk. Approved shared collector field builder retaining three-decimal precision, order and distinct queue, top-entity and MCP details.
- `aetower-core/src/adapters.rs:668–684,721–737,897,964,1039,1103,1299,3904,3955,4012` repeats context defaults and Chau7 session metadata. Medium risk. Use a single empty adapter context with explicit real data overrides and a shared optional session projection. Preserve detached status and association semantics.
- `aetower-core/src/bench.rs:76,128` repeats host construction. Keep warm-up and measured intervals distinct. Share only identical fields, preserving zero defaults and avoiding new clone costs. Approved with the above core design.

### #9 · B–D · Indexed storage classifications

`test_storage_reclaim_policy.py` found six repeated protected-data clauses in 0.097 s. Seven fixture classes now share one disjoint SQL expression, passing in 0.110 s. Both materialized totals use this expression. The internal generation changes so previous cumulative estimates cannot hide the correction. Retain the original capture time when repairing derived summaries. Only stale derived snapshots are invalidated. Six focused Rust tests including migration, strict Apple-target Clippy and quality checks passed. There is no change to live cleanup eligibility or returned keys.

### #9 · A · MCP descriptors

`aetower-mcp/src/tools/descriptors.rs:400–439,443–455,469–476,491–496` repeats background options and descriptions for cache-first actions. Lines 726–764 repeat integer bounds and defaults across signed and unsigned properties. Medium drift risk. Share identical properties and a typed integer renderer. Preserve each action’s limits, fields, ordering, exact text, visibility and serialized tool schemas. Compare rendered descriptors before and after.

### #9 · A · History retention

`aetower-persistence/src/lib.rs:1312–1361` repeats pruning and maintenance for target and hard caps. Only one path rechecks cancellation before delete. High risk of extra deletion after cancellation. Planner recommends one ordered choice of target and reason, one cancellation check and one post-trim report update. Preserve target precedence and existing reasons. The history reference grouping implementation at `aetower-history/src/lib.rs:700` is a test oracle and remains independent.

### #9 · B–D · Shared Rust policy

- Fresh and upgraded stores now take 27 schema statements from the same transactional installer. The schema check caught the divergent installers in 0.089 s. Two upgrade and rollback fixtures pass in 0.093 s including reopen, dirty data and unrelated objects.
- Seven writer-policy checks pass in 0.130 s after reproducing the path-prefix divergence in 0.097 s. Slash-only hints provide no evidence. Exact, directional and repository-root fallbacks retain their distinct meanings.
- Resolving an entity, PID and sampling context now takes one snapshot. Four gate failures in 0.243 s became green in 0.094 s. Five Rust cases cover missing identity, no PID and stable lookup.
- Flat tool options compose common cache, mode and projection parameters. Six policy tests went from red in 0.152 s to green in 0.090 s. Twelve focused Rust tests pass. Deep-scan advertised defaults of 8/120 differ from runtime fallback 5/80. Both are preserved pending explicit contract approval.
- Core projection guards caught eight repeated projections and eight repeated tails (0.160 and 0.134 s). Five checks now pass in 0.099 s, along with 80 core tests. Reviewed detached sessions, ordering, precision and defaults.
- Nine descriptor checks passed in 0.122 s after identifying repeated field declarations in 0.113 s. Eighteen focused tests passed. Compared complete serialized tools/list before and after the extraction. Read-only 48 tools (26,829 bytes), operator 49 tools (28,088 bytes), identical in both modes.

### #9 · B–D · Retention and Swift policies

- The retention gate failed in 0.104 s. Injecting cancellation just after the count left only 2 of 6 rows. The single guarded prune now retains 6 of 6, with the original cap precedence, diagnostics and error propagation. Both checks passed in 0.094 s and 34 persistence tests passed.
- Four direct Trash shortcuts bypassed the full rule (0.157 s). All now share the same eligibility check (0.118 s). Nineteen portable tests covered placeholders, hard links and review-only cases. Volume capacity enrichment was stubbed on Linux. No files were trashed.
- Two elapsed-time implementations failed in 0.172 s. One formatter keeps the older-event clock styles distinct. Three checks passed in 0.227 s. The file-size checks went from red in 0.149 s to green in 0.155 s. A mutex serializes decimal formatting. Growth checks found nine uses in 0.180 s, clean in 0.151 s. Explicit zero takes priority over previous and baseline, with lazy evaluation and safe signed limits. Binary monitor units remain distinct.
- The process check failed in 0.075 s, passed in 0.143 s. Panel and quick action now require matching preview identity, action and target coverage. The fake bridge recorded zero executions for mismatch and one for approval. The remote check rejected five host shortcuts in 0.127 s. Both views use exact host and owner matching. Thirteen link tests and 31 portable Swift policy tests passed.
- The new 60-token, 2% jscpd gate rejected a 52.14% synthetic clone in 0.514 s and a 2.03% intermediate Rust tree. Final production Rust 1,144 lines (1.54%), Swift 680 (0.95%) in 0.828 s combined. The original full clone checks including test code remain enabled. Individual and combined changes added zero fingerprints. All Rust including tests still measures 2.90% (224 fingerprints), Swift UI 0.94% (51). This is a production budget with a full-tree regression check.
- 314 MCP and 251 other Rust tests passed. 284 Python cases, two Darwin-only skips. Strict Apple-target Clippy (type checking with native link metadata), Swift 6 parsing, quality, reachability and contract gates passed. Diff review covered transactional installation, cancellation before mutation, publication order, stale identity checks, preserved wire shapes and typed failures. Native macOS build and integration checks remain with Actions.

## Wave 4 · #2 · A · Rust report subprocesses

Baseline `1c75d56`. Read-only ownership review under `rust/crates/aetower-mcp/src/reports`.

- `repository_scorecard.rs:903–1014` polls two processes for exit before draining piped stdout/stderr. High risk of stalls and unbounded reads after exit with inherited descriptors. Use a single bounded, nonblocking I/O loop with a deadline, close on exit and reap on all errors.
- `storage/repo.rs:1064,1158,1218,1349` repeats that order across four Git lookups. The last writes the entire ignore request synchronously before starting the timer, risking permanent deadlock on simultaneous backpressure. Use the same deadline for sending and receiving. Preserve budgets and distinct status and fallback behavior.
- `process/resources.rs:166–223` stores potentially sensitive lsof output in a named file and discards cleanup failures on several exits. Capture without a visible file. Keep no-match handling and a deadline.

### #2 · A · Native Rust resource owners

- `aetower-collector/src/lib.rs:1326,1392,1403` retains Mach host send rights per sample and may skip processor buffer release on zero cores. High. Use scope-bound releases on every return.
- `aetower-sensors/src/platform.rs:80–89,169–173` drops SMC connections but retains matched service handles. Release the service immediately after open on either outcome. Matching consumes its own dictionary.
- `aetower-mcp/src/reports/storage/events.rs:350–390` leaks earlier CF strings on partial array initialization failures. Own individual acquisitions before any fallible operation. Keep array release ahead of its strings.
- `aetower-mcp/src/transport.rs:139–151,215–300,728–738,806–831` relies on the socket pathname to wake accept. Unlink or replacement can hang teardown or remove a replacement. Bound waits and disconnect active peers. `aetower-ffi/src/lib.rs:1554–1585,2064` uses split slot locks during server swap. Serialize replacement.
- `storage/incremental.rs:69–109` maintains a process-wide worker after the last server exits. Use lifecycle ownership, stop and join without disrupting live scans. Terminal report retention at `storage/jobs.rs:574–605` belongs to #15.

### #2 · A · Remaining Rust lifetimes

- `aetower-helper/src/main.rs:505–515` can abandon eslogger on a polling error. Reap on early errors. `aetower-bench/src/main.rs:50–60,148–155` can detach the benchmark collector on pre-connect failure. Bound accept and always join.
- `aetower-core/src/adapters.rs:376–385,1271–1331` detaches the reputation task, retaining state and credentials across opt-out. Guard against obsolete jobs and stop. `aetower-reputation/src/lib.rs:46–63` can outgrow a metadata-only size check. Bound actual reads.
- Reviewed the joined history and diagnostics writers, scoped refresh workers, owned kqueue and bounded Chau7 client. System markers have a generation fence and bounded child cleanup. Declarative handlers and test fixtures are excluded.

### #2 · B–D · Report commands

`test_report_commands.py` flagged six unmanaged subprocess and output paths in 0.082 s, clean in 0.081 s. One caller owns the child, closes input, drains both outputs with a 16 MiB ceiling per stream and reaps on errors or deadline expiry. No detached readers or named resource dump. Eighteen focused tests passed with local socket access, including 1 MiB in each direction and stalled/continuous writers. Strict Apple-target Clippy and quality checks passed. Verified nonzero lsof no-match handling and existing timeout text.

### #2 · B–D · Native resources and Git

- `test_native_lifecycle.py` rejected four leaks and a synthetic success-only SMC release (0.082 s). Five checks now pass in 0.109 s. Eleven collector tests and a focused FSEvents test passed, two manual benchmarks ignored. A local harness compiled the real acquisition and disposal bodies against mock platform symbols, validating order and counts in 17 cases including partial allocation, nulls and zero cores. Actual platform calls require macOS.
- The Git lifecycle rule rejected four loops in 0.104 s and a synthetic call in 0.076 s. Three checks passed in 0.091 s. Six repository tests pass including 4,096 ignored paths (588,714 bytes). The same nonblocking runner handles all four commands. Git ignore timeout still returns an empty set. Other I/O errors now use the same local ignore fallback as launch errors because the shared runner surfaces I/O errors uniformly. Reviewed scan budgets, command arguments, release order, integer bounds and cloned paths. No new fingerprints in the first three batches.
- Delayed CI update for Wave 1. GitHub macOS quality jobs for #78 and #80 passed, including the combined release-site build. #79's initial job was cancelled before it started and was requeued.

### #2 · B–D · Rust commands and input lifetime

- `test_tool_lifecycle.py` rejected three original failures and synthetic early returns in 0.112 s. Four checks passed in 0.119 s. Polling failure reaps the child before propagating its error. The collector uses scoped ownership, cancellation and a five-second absolute deadline, even when export fails before connect. Eight helper and three benchmark tests plus a 36-metric loopback export passed. Local error injection verified child termination, reaping and preservation of the poll error. eslogger itself requires macOS.
- `test_reputation_reader.py` failed in 0.115 s and passed in 0.088 s. Open nonblocking, check the opened object and read at most the reported length plus one byte. Seven tests covered an unconnected FIFO, null device, growing and shrinking input and unchanged hash output. The only lockfile change adds a direct edge to the existing libc for the Unix flag.

### #2 · B–D · Transport and listener lifetimes

- The shutdown check found seven defects in 0.216 s and a synthetic pathname wake regression in 0.074 s. Two real teardown tests timed out. Both now pass, alongside five more transport and three FFI tests (including concurrent starts). A private wake channel interrupts poll, active streams disconnect before join and client slots are scoped. Normal stop/rebind preserves the new owner. Device/inode comparison and unlink are separate syscalls, so the socket directory still needs its existing private permissions.
- The worker gate found both a static handle and a noninterruptible sleep in 0.152 s. Listener and worker checks now pass in 0.093 s. A lease is acquired at first connection, shared by live listeners and released after clients stop. The last owner signals, unparks and joins. The service test verifies single-worker execution and three restart cycles. Existing durable job fencing and graceful completion of a claimed job remain in force. Reviewed drop order, unblocking peer writes, failure handling and publication. All 325 MCP tests, Apple-target Clippy and combined clone checks passed.

### #2 · B–D · Reputation and backend verification

`test_reputation_lifecycle.py` found a detached worker and missing stop in 0.126 s, rejected a synthetic violation in 0.142 s and passed in 0.116 s. One job per engine uses revocable credentials and never owns adapter state. Opt-out, stop and rekey invalidate queued publication. An already transmitted request may still complete under its existing timeout. Join occurs after releasing the adapter lock. Four offline race/error tests cover re-enable, rekey, stop, restart and panic. No live credentials used. The existing verdict cache's size and expiry remain for #15. All 261 other Rust tests and 307 Python cases (two macOS-only skips) completed without failures. GitHub macOS quality jobs for #99 and #101 later passed.

### #2 · A · macOS process owners

`macos/Sources/AetowerUI/BrowserTabAutomation.swift:61–86`, `StorageRuntimeStorage.swift:171–189`, `LocalMcpClientRegistration.swift:597–641` wait for termination before draining captured pipes. High risk of false timeouts, hung readers after inherited descriptors and abandoned children after a terminate signal. One internal capture helper should drain both streams concurrently, cap retained data, respect the operation deadline and close/reap on all paths. Preserve existing mappings for errors, statuses, arguments and whitespace. Explicit launches of Quick Look, Chrome and automation shortcuts intentionally outlive their caller and have no captured pipes.

### #2 · A · macOS window and network owners

- `AetowerApp/AetowerApp.swift:1062–72,1108,1172–1205,1227–29` shares a state across WindowGroup scenes. Each task permanently registers a captured termination observer. A cancelled delayed start can restart state after last close. A single scene closure stops all. High. Use one delegate termination hook and one keyed scene lease per window, cancelling pending startup and stopping only after last close. Preserve the independent MCP lifetime.
- `AetowerUI/FleetView.swift:7,25–36` starts the service without view disappearance cleanup. `FleetService.swift:207–209,238–270` retains connections through their own callbacks and removes map entries without releasing all handlers. High. Stop on disappearance, ignore hidden toggles, clear handlers and close the exact connection on all outcomes. Existing timer, listener stop and inbound deadlines are already scoped.

### #2 · A · AppState ownership

`macos/Sources/AetowerUI/AppState.swift:928–942,1736–48,5706–46` retains self across perpetual waits. `:143–155,2516–2595` detached maintenance may outlive the owner and publish after cancellation. `:956–1018` omits persistence, storage paging and title tasks and some loading flags. `:1904–43,2119–26,2882–96,5843–5858` old completions can erase replacement tasks or publish obsolete data. `:916–17,1710–48` restarting cadence cancels configured scheduled scans. Use weak waits, complete stop cleanup, post-await cancellation checks before writes and preserve configured scan scheduling. High impact on restart and release.

### #2 · A · Browser settings and filesystem callback

- `SettingsView.swift:137–146,2090–2161,2242` delayed confirmation, launch and probe tasks outlive disable, reset and disappearance. `BrowserAttributionSetup.swift:204–214` retries after cancellation and can spin. High risk of stale configuration writes. Track operations, cancel before replacement and guard every publish. Propagate cancellation out of probes and polling delays.
- `StorageRootChangeMonitor.swift:415–456` passes an unretained monitor pointer to queued callbacks, ignores start failure and relies on explicit stop. High use-after-release risk. Make the callback stateless and release streams on failed setup or teardown. Existing journal buffering, LagMonitor invalidation, OAuth dismissal and generation-fenced process probes have distinct ownership.

### #2 · B–D · Window lifetimes

The window gate found a discarded observer, cancellation-insensitive startup and unconditional stop in 0.147 s. Both checks passed in 0.073 s. The app delegate now owns shutdown and a package-scoped window set. Three Swift 6 tests cover duplicate appearances, first-window close, cadence changes, last-window stop, restart and termination during delay. Parsing, source reachability, quality and diff checks passed. MCP still stops on app termination. There is no new published export.

### #2 · B–D · macOS network, capture and browser settings

- Fleet gates failed on three defects in 0.124 s, four new checks passed in 0.136 s. Twelve Fleet checks and nine offline Swift tests with Network and AppState doubles cover visibility, replacement, peer removal, send failure and deallocation. Cleanup clears the exact callback identity before cancellation.
- The Chrome capture gate failed in 0.091 s, synthetic control in 0.103 s, green in 0.083 s. The second gate caught nine runtime and registration locations in 0.098 s, green in 0.087 s. A shared nonblocking poll loop closes descriptors, applies 16 MiB per stream and terminates the owned process group before reaping on timeout or cancellation. Nine portable tests including 512 KiB per stream, ignored TERM and inherited writers, and three wrapper probes passed. Reviewed separate output, whitespace, nonzero exit and timeout wording. Darwin spawn declarations require macOS CI.
- The settings check caught six issues in 0.129 s and passed in 0.122 s. Two portable Swift cancellation tests exercised both success and failure after cancellation plus pre-cancelled work. An extracted publication path typechecked in Swift 6 with a stub workspace. An in-memory revision invalidates pending writes even after another window resets an empty endpoint to empty. Configuration storage keys and published signatures are unchanged.

### #2 · A · Additional publication paths

`AppState.swift:3243–3271,5602–5605` also finishes cancelled ownership refreshes and checks diagnostics cancellation only before the actor hop. High risk of an old publisher mutating a replacement task. Test cancellation on the main actor before writing either result.

### #2 · B–D · App tasks, filesystem events and verification correction

- First AppState gate found 20 hazards (0.117 s) and then two more exits in 0.110 s. Green 0.142 s including synthetic cases. Four Swift cases and 26 related checks pass. An isolated mock harness tested actual start, stop, activation, policy, fetch and maintenance against a blocked bridge. Observation typechecked but the Linux library could only link the harness with its Observation attributes removed. Cadence changes keep the independent schedule, and cancelled operations cannot clear new tasks on the main actor.
- FSEvents checks rejected all three issues in 0.092 s and passed in 0.099 s. Seven portable cases with CoreServices doubles covered failed startup, exact release order and callback after teardown. No callback now needs the monitor pointer.
- The combined suite caught the new command runner reading environment values outside the startup configuration module after #162 merged. Approval review blocked #163. The unchanged environment gate reproduced this in 0.219 s. Correction `cafaa91` uses the startup snapshot for child processes. Nine checks passed in 0.458 s plus six command tests including PATH discovery. A combined 327-case script run passed with two platform skips.

### #2 · A · Website and release Worker

The site shell and generated pages are static. `site/index.html:32–45` contains JSON-LD only. `infra/release-router/src/worker.js:49–84` omits client abort propagation and tees a cold-cache response before awaiting a cache write. The original branch can buffer a full release and go unread on successful re-match, or the clone can be abandoned on failure. High resource risk. Forward the signal, stream ordinary requests while caching under the event lifetime, dispose unused branches and retain cold-range, conditional and direct-fallback semantics. Avoid awaiting a single tee cancellation before returning the other branch.

The independent fix in PR #164 passed 316 isolated script cases with two platform skips before merging. After integrating that corrected configuration, the updated #163 candidate `086434f` passed 318 isolated cases with two skips. Both snapshots passed production duplication and reachability checks.

### #2 · B–D · Release streams and final review

The new check caught missing abort propagation, lifecycle ownership and unused branch disposal in 0.112 s. A synthetic case failed in 0.085 s and both checks passed in 0.117 s. The Worker streams ordinary downloads while a handled write runs in waitUntil, forwards the caller signal and cancels abandoned branches without waiting on the other consumer. Conditional cache misses still retain original bytes until re-match to avoid returning different alias contents on fallback. This can temporarily buffer a large release. Node 24.22.3 offline integration with strict unhandled rejection handling passed in 0.140 s, including cold 200/206/304, rejected writes, cancellation, no-op cache and failing scheduling. No deployment. Cloudflare disconnect delivery remains platform dependent.

The old #163 PR retained six paths in its review against an earlier base. It was closed and replaced by three-file #165 against corrected master. The new tree was compared byte for byte with the tested corrected candidate. The combined suite passed 329 Python cases (two platform skips), 325 MCP and 261 other Rust tests, strict Apple-target Rust analysis, portable Swift suites, source checks and per-batch duplication comparisons. Reviewed persistent paths, task publication after cancellation, resource drop order, reaping, wire shapes and all newly introduced error exits. Native frameworks and hosted CI remain separate evidence.

## Wave 4 · #3 · A · Rust storage I/O

Baseline `347cafc`. Rust code is synchronous. The relevant dependencies are between SQLite statements, files and process calls.

- `aetower-mcp/src/reports/storage/state_store.rs:2242–2277,2649–50,7706–7739` runs two independent SELECTs per accepted dirty candidate. Up to 16,385 statements at the 8,192-row cap. High. Use one bounded query for exact bytes plus one domain-prefix projection, preserving prefilter LIMIT, debounce, deferral and rank. Verify statement counts independently of candidate count.
- `storage/ownership.rs:344` reloads the full dirty table per boundary via `state_store.rs:4877–4905`. `storage/repo.rs:106–117` runs a MAX per repository via `:4860–75` even when forced. High. Batch dirty paths and times once per pass, use component-aware membership, and retain freshness behavior.
- `storage/repository_artifacts.rs:208–209` and `storage/report.rs:1528–1530` run independent Git reads in series on already-batched paths. Medium. Bound overlap to probes of one repository, keep serial processing between repositories, and test overlap without timing assumptions. Writes, transaction ordering and rate limits stay serial.

### #3 · A · Staged publication, history and growth queries

- `state_store.rs:6503–6520,6544–6552` streams a read-only staged generation but looks up previous physical bytes once per row. High at large index sizes. Join the unique active path once, explicitly project the decoder columns and preserve zero fallback for new paths, streaming, errors and transaction ordering.
- `state_store.rs:5009–5017,5072–5104,5136–5165` loads per-root and per-repository totals individually for up to 40 groups. `:5357–5406,5437–5455` queries anomaly baselines up to 100 times. Medium. Batch ordered daily totals and baseline averages with exact original filters. Retain the strict midpoint and all candidate semantics.
- `reports/history.rs:390–419` requests ten diagnostics searches which each sync and scan a log via `aetower-diagnostics/src/lib.rs:438–476,647–664`. Examine transport boundaries and preserve each search's independent tail. `reports/export.rs:41–49,77–87,105–112` repeats the same page and summary across history, health and AI sections. Reuse requested successes while retaining degraded AI-only results. Exclude dependent history pagination, serial transactions and rate-limited external lookups.

### #3 · B–D · Rust scoring and growth

- The dirty gate detected the per-record queries in 0.086 s and passed in 0.087 s. Traced cold and warm runs with 1 and 8,192 candidates fell from [6, 6, 16,388, 16,388] statements to [5, 5, 5, 5]. Three existing compaction statements precede two scoring reads. Eighteen targeted Rust cases cover ordering, prefix conflicts, Unicode and row selection.
- The growth gate detected seven issues in 0.127 s. Four checks passed in 0.103 s. SQLite traces on the real SQL show one prior-byte projection for either 1 or 1,000 staged rows. The three ranking, volume and anomaly statements remain three at 1 and 150 scopes. The SQL applies the strict midpoint before grouping by day, bounds top scopes before projecting daily history, and keeps duplicate candidates from multiplying historical samples. Latest scan is shared. Eleven Rust growth and generation tests including decode-error rollback passed. Reviewed mutation order, parameter indices, duplicate mounts, path escaping, ceilings and the stable column layout. Strict Apple-target Clippy passed.
- Git overlap rule failed in 0.122 s, synthetic serial variant in 0.224 s, green in 0.074 s. Twelve Rust and nine related checks passed. Independent reads overlap within one root, capped at two scoped workers with serial fallback on thread exhaustion. Status commands sharing an index remain ordered. A condition-variable test checks actual overlap and unwind without inferring an elapsed-time speedup.
- Diagnostics cannot be replaced by one broad public query without changing the order or losing ring-only matches. Each result depends on a different file-order tail followed by merge, deduplication, filtering and truncation. Preserve the published single-query trait. Review private file-read reuse under #15, with explicit invalidation.

### #3 · B–D · Rust ownership, workspaces and exports

- Dirty snapshot rules detected real and synthetic repeats in 0.141 s and passed in 0.082 s. Thirteen Rust tests passed. One SQLite read covers four nested boundaries or 1–24 warm workspaces. Cold and forced passes skip it. The closest component owns each event. This preserves literal wildcards and sibling paths, shields outer roots and propagates timestamp read failures, including a dropped table.
- The export gate caught two duplicate lookups and an unconditional AI page in 0.126 s. The synthetic variant failed in 0.089 s and the fixed code passed in 0.079 s. Four Rust tests cover all eight section combinations, distinct time windows, redaction, event order, required errors and AI-only warnings. Data reuse ends at the response boundary. Snapshot, history, diagnostics and live timestamps retain their existing fields.

### #3 · A · macos/Sources

- `AetowerUI/StorageRuntimeStorage.swift:48–80,129,190–194` serializes five independent Docker reads before a dependent volume inspection. High latency. Bound concurrency and prove overlap with a recording runner. Keep mutation and verification order strict.
- `StorageView.swift:294–296,8269–8274` repeats the freshly verified inventory and allows cancelled probes to publish. Medium. Reuse verified results when present, prevent stale publication and coalesce concurrent reads, keeping the manual fallback for incomplete cleanup.
- `RepositoryGitHubProviderClient.swift:51–82` already starts four concurrent independent calls once repository metadata has authorized the read and supplied defaults. Add a regression test for overlapping transport spans and failed metadata. Cloudflare status requires one request. Preserve serial device login, refresh, repository installation, polling and launch dependencies.

- `LocalMcpController.swift:60–68,149,161–162,209–215` inspects registration twice at successful startup and up to three times on first registration. `LocalMcpClientRegistration.swift:105–109,156,178,233,325,485` may launch a version probe and client lookup per inspection. Medium. Retain the single final refresh and every failure path. Do not reorder removal, addition or verification.
- `AppState.swift:299,5544–5549` runs synchronous bridge reads and a separate OSLog scan in the foreground. High. Preserve bridge ordering, isolate the independent log scan, and cancel stale publication. Exclude history gated by nonempty summary, live writer safety checks per deletion, and refreshes depending on ownership.

### #3 · B–D · macos/Sources

- Diagnostics and inventory rules failed in 0.121 s and passed in 0.101 s. Four portable Swift tests cover overlap, cancellation, joined refreshes and invalidation during cleanup. The grouped engine reads stay ordered while OSLog runs independently. Swift 6 type-checked the closure with test bridge declarations. Verified inventory is used directly unless cleanup returned none.
- Startup gate failed in 0.116 s and passed in 0.087 s. Four mocked controller cases preserved registration order, status on failures and restart behavior. Type-checked with Observation, executed without the macro in the Linux harness.
- Docker gate failed in 0.101 s and passed in 0.122 s. Six offline tests recorded a maximum of three simultaneous reads and kept required and optional failures, volume inspection, cleanup and verification ordered. No Docker writes ran.
- Provider gate rejected serial reads and direct SwiftUI requests in 0.123 s and 0.104 s. Green in 0.183 s. Six portable tests cover the four overlapping requests after metadata and metadata-only 403. An intentionally serialized client failed within the two-second test deadline.
- Combined Rust candidate passed 335 MCP tests and strict Apple-target Clippy. Through Swift, 361 Python tests completed with two platform skips. Reviewed query filters, work ownership, cancellation, fallback paths and unchanged public output. Native SwiftUI, AppKit and real OSLog execution require macOS.

### #3 · A · Website and delivery

- `infra/release-router/src/worker.js:30–106` serializes cache miss, origin fetch and cache verification for conditional responses by necessity. Background writes already overlap ordinary responses. Static HTML has no render-time fetches.
- `scripts/deploy-website.sh:32–45` serializes 15 independent HEAD requests and checks the appcast twice. Medium. Bound parallel reads with ordered reporting and check both appcast fields on one response. Test with local fakes only.
- `scripts/build-site-pages.py:338,446,569–580` reads each document twice. Low. Reuse its lines for metadata and rendering. Check identical generated pages and count reads.

### #3 · B–D · Website generation

- Counted Markdown input reads before rendering. The real gate failed in 0.249 s. Each of 27 documentation sources now supplies both metadata and HTML from the same lines, reducing document reads from 54 to 27. The four standalone Markdown pages still read once each. The check passed in 0.219 s. All 35 generated HTML pages and the sitemap matched byte for byte. Shell links, destinations and page order are unchanged.

### #3 · B–D · Await-in-loop guard

- The Swift and Worker gate rejected serial item loads, repeated probes and network calls in synthetic braced loops. A Swift argument label initially caused false positives, now covered. The clean scan took 0.163 s. It permits paced delays and a counted list of polling operations from browser readiness, status polling and device login. The lexical check cannot infer transitive I/O through helper calls or arbitrary unbraced JavaScript. Rust runtime I/O is synchronous, guarded by the query and overlap tests above.

### #3 · B–D · Website smoke checks and closeout

- The gate rejected the former serial script and synthetic duplicate appcast reads. Six checks passed in 0.351 s. A four-process barrier proved overlap. Fifteen pages now run in bounded groups, followed by one appcast request checking status and marker on the same final response. The test excluded proxy headers and verified ordered output, nonzero curl status, early failure and reaped children. No live network or deployment was used.
- Rechecked the shell, diff, failure handling and the full suite of 371 Python tests (two platform skips). Rust and Swift regression evidence is above. PRs #170–179 contain the native batches. The remaining three batches cover documentation, loop review and deployment verification. No change to endpoints, response schemas or release content.

- Final compatibility review added the missing-executable case. With an empty command search path, the first runner returned 1 for missing curl. It now exits with the shell's original 127 and reports the cause. The gate went red in 0.088 s then green in 0.082 s. All seven website cases passed together in 0.545 s and the suite ran 372 tests with two platform skips.

## Wave 4 · #6 · Projections and payloads

### A · SQLite storage and site

- `rust/crates/aetower-mcp/src/reports/storage/ownership.rs:324` loads the previous ownership generation even on a forced rebuild, hydrating 31-column artifact rows and JSON in `state_store.rs:4715–4869`. `repo.rs:97–101` loads ineligible workspace rollups and full inventory cache values when only repository roots are used. High. Skip ineligible loads, project roots where possible and test unchanged boundaries.
- `storage/state_store.rs:2477–2522,3177–3191` copies dirty paths into Rust for three scalar aggregates or a single Boolean. Medium. Use SQL aggregates and EXISTS with exact case-sensitive component matching, including overlapping roots and literal wildcards. Preserve sampled paths and transaction scope.
- `storage/state_store.rs:6437–6500` loads the staged generation for growth within the publish transaction. Inspect rollback and corrupt-row invariants before removing any column. No raw SELECT wildcard found. Keep intentionally complete scan, ownership and export results where splitting the public response would change its contract.
- `scripts/prepare-site-images.py` already caps compressed HTML and rejects executable scripts. `site/index.html` and `scripts/build-site-pages.py` emit static JSON-LD only. No GraphQL fragments, ORM entities, browser data store or SSR hydration. Retain the existing page budgets.

- `state_store.rs:4225–4266` sorts and fetches full inventory records for three key-only consumers in `storage/report.rs:900–910`, `ownership.rs:300–303` and `repo.rs:95–96`. Use a scoped key projection. `storage/tests/mod.rs` deliberately corrupts the staged device column in the generation rollback test. Publication must decode and validate the **entire** row. Exclude that write-path load. `storage/projection.rs:138–143,219–230` debug reads a snapshot to report five fields. Prevent full hydration without changing snapshot validity rules if feasible.

### #6 · A · Native clients

- `AetowerUI/TimelineView.swift:265–268`, `AppState.swift:1064–1106` hydrate five minutes of system snapshots every 30 s to retain 25 non-live PIDs. High. Use bounded descending history pages only if cursor semantics preserve ties, PID filtering, timestamp semantics and failure visibility.
- `ProcessActionController.swift:94,221–227`, `AppState.swift:5237` ask for 25 actions, panel shows five at `ProcessOperatorPanel.swift:939–940`. `AppState.swift:2761,5123` request six stacks for four slots, `:2816` eight self-memory regions for six slots. Medium. Verify summaries and public state before narrowing each.
- `DiagnosticsView.swift:101,125–130,670–721` starts a vmmap query on initial Health display. Defer until Memory is visible, retain cached/manual refresh and summary fallback. `RepositoryGitHubProviderClient.swift:198` requests five workflow runs and embedded PRs for two slots at `RepositoryView.swift:470`. Check export and persistence contracts before reducing. Keep all PRs, checks and branch-matched deployments feeding aggregate state. Fleet snapshots and bridge ownership responses are wire contracts.

- `aetower-diagnostics/src/lib.rs:438–461,647–664` reserves four times the unchecked query limit even for empty logs. `aetower-ffi/src/lib.rs:1017–1024,1471–1479,4958–4966` forwards a u32. High. Grow only as entries arrive, avoid cloning the whole event ring for one result and preserve ordering, filtering, tail selection and lock behavior.
- `aetower-mcp/src/reports/history.rs:451–480,491–551` requests 256 snapshots even with one remaining. A requested 257 can become 512. Health and quality hold up to 20,224 full snapshots for three scalar fields. High. Enforce the caller's cap on the last page, preserve newest-first selection and project a compact point immediately. Test duplicate and regressing timestamps, short pages and request ceilings.

### #6 · B–D · Scalar storage reads

- The projection gate rejected both dirty-path scans in 0.265 s and rejects synthetic SQL wildcards. All three checks passed in 0.230 s. The summary now reads one count and two timestamps, the lease decision reads one Boolean, and the sample remains separately bounded. Twenty-two Rust tests passed including case sensitivity, literal wildcards, non-ASCII, empty and overlapping roots, a match after the old root cap and concurrent leases. Preserved transaction boundaries. A failed aggregate marks an unknown gap instead of presenting the index as clean.

### #6 · A · Snapshot delivery and local history

- `aetower-mcp/src/tools/snapshot.rs:52–85` deep-copies an unchanged snapshot after a negative conditional read. The live data source has a scalar sequence accessor at `aetower-ffi/src/lib.rs:2113`. High for polling. Check it before warmup, preserve the zero sequence and advance races. `aetower-ffi/src/lib.rs:1541–1547` copies the latest snapshot before serializing it. Pin its existing immutable Arc across serialization instead.
- `StorageCleanupPersistence.swift:53–64` reads the whole append-only audit log to display 40 entries. Medium. Read the tail in blocks with deterministic handle disposal, preserving blank lines, Unicode and malformed-record behavior.
- Process action history limits feed the upstream four-times candidate window before text and event-type filtering at `reports/process/process_action.rs:240–248`. Narrowing from 25 to five can drop valid actions. Preserve it. Self-memory totals are independent of truncated region details. Workflow runs have only two displayed slots, branch and rerun IDs remain required.

### #6 · Further projections and verification

- `reports/history.rs:742–862` reboot reports hold 2,048 full snapshots but use timestamps, sequence, boot session and five names per boundary. `tools/snapshot.rs:455` investigations retain up to 512 snapshots to select two. Preserve the boot metadata, event lineage, stable sort and the exact endpoints, including pages sharing a timestamp. Check narrower retention before changing the implementation.
- Diagnostics gate rejected eager allocation in 0.099 s and passed in 0.080 s. The previous extreme-limit test panicked. All 22 tests now pass. Ring references and actual log rows remain available across selection and only winners are cloned. History gate failed in 0.119 s and passed in 0.092 s. The one-snapshot case used to read 256. Fourteen history and three related tests cover the last page, error handling, duplicates, regressing clocks, stalls and ceilings up to 20,000. Full page decoding preserves quarantine checks.
- Forced projection rule failed in 0.097 s then passed in 0.107 s. Fourteen Rust cases verify zero prior rollup reads for forced refresh and one for normal refresh. Report scope rule failed in 0.084 s and passed in 0.092 s. Fourteen more Rust cases include poison data outside the scope and a failed memo probe. SQLite still scans keys for exact root selection. The memo does not save or reuse a result on projection failure.
- Snapshot gate failed in 0.094 s, passed in 0.127 s. Nineteen snapshot tests passed. Only stale, zero or racing sequences can require a payload after a conditional miss. The export path pins the immutable value and releases the engine lock before serializing.

### #6 · B–D · Native requests and exclusions

- Timeline gate failed in 0.081 s then passed in 0.110 s. A fixture with 250 rows and 25 finished PIDs needed one 32-row read. Twelve Swift tests exercised equal timestamps, a 500-row tie ceiling, shortened pages, owner teardown and cancellation. The harness used generated model declarations, a mock bridge and the Linux Swift toolchain's shared-library linker workaround for Observation. Actual app integration requires macOS.
- The Memory and workflow checks went red in 0.081 s and passed in 0.138 s. Six transport fixtures verified branch, two runs and omitted embedded PRs after authorization. Memory now fetches six regions when the section is visible. No change to the query for process samples because their truncated thread count is shown. Wakeup attribution groups all six inputs. Entity profiles use the first four ranked stacks in both displays. The gate detected four stale sites in 0.101 s then passed in 0.124 s. Seven ranking fixtures and checks for default and explicit counts passed.
- The cleanup-history gate failed in 0.082 s and passed with the existing persistence guards in 0.094 s. Eight Swift tests include a two-megabyte log read in one 16 KiB block, split Unicode, blank lines, malformed recent records and reader failure. Memory now depends on recent records and the longest line, not all historical records. Old malformed bytes outside the requested suffix no longer hide recent valid entries.
- Tested the proposed snapshot debug projection with four corrupt but syntactically valid fixtures. Missing volume states, an invalid offender, coverage outside UInt8 and a negative unsigned count all passed a five-field SQL projection, hiding a missing-baseline diagnosis. Retain the full typed decode for this integrity check. Reboot projection guard failed in 0.114 s and passed in 0.084 s. Eighteen tests confirmed boot metadata, session boundaries, shutdown fallbacks, ties and diagnostics.

- Investigation gate failed in 0.166 s, passed in 0.083 s. Twenty targeted Rust tests checked errors, two-page limits and equivalence to stable sorting and adjacent deduplication for 1,024 timestamp and sequence combinations. Only the two endpoints survive between page reads. Final verification passed 348 MCP and 263 other Rust tests, strict Apple-target Clippy and 404 Python tests with two platform skips. A final workspace format check found one FFI line break before that batch reached GitHub. Corrected and reran formatting, reachability, architecture and clone checks. Contract review retained public pagination cursors, JSON fields and FFI signatures.

## Wave 4 · #10 · CPU and render performance

### A · Rust workspace

- `aetower-ffi/src/lib.rs:1072,1090–1166,1360–1458,1501–1511,2129–2165` uses the same exclusive mutex for rendering snapshots and potentially slow history reads, maintenance or clearing. `aetower-core/src/engine.rs:2023–2034` already guards the store. `aetower-persistence/src/lib.rs:1060–1070,1111–1123` can flush and VACUUM. High. Confirmed historical finding 7. Keep lifecycle stop exclusive, pin shared engine access during reads and preserve serial mutations. Test with a gated slow reader and simultaneous snapshot, and without adding an exported engine handle.
- `aetower-ffi/src/lib.rs:1270–1289,1314–1326,1348–1353` also holds the global lock through helper, network and session calls. High. Serialize these effects with configuration rather than blocking independent snapshot readers. Preserve existing error-bearing signatures, avoid an unchecked panic if the exclusive guard is poisoned. Keep shutdown ordering and subsystem locks.

- `aetower-core/src/adapters.rs:813,1013–1023,1235,1730–1733` copies the whole signing cache each tick and synchronously runs codesign on misses. High. Copy only current-path hits, deduplicate misses and bound waits. Keep eager connected-entity coverage, the four background resolutions, and the unknown/unsigned distinction. Address durable cache eviction and freshness in #15.
- `adapters.rs:969–972,3215–3233` lowercases the same four strings for every entity/process combination. Medium. Prepare normalized helper keys once per sample and query keys once per entity. Preserve input order, PID, path and substring semantics.
- `aetower-history/src/lib.rs:405–438,594–690` scans a potentially quadratic pair graph every tick although pair counts are sampled once per five ticks. High on dense graphs. Reuse at most one suggestion set until the graph, membership, names or compaction change. Preserve pair selection and preexisting suggestions.
- No per-loop Rust regex construction surfaced. Retain one-time CLI and build operations, graphs that actually require every pair, and serial transaction ordering.

### #10 · B–D · Rust processing and lock scope

- Signing gate failed in 0.102 s, passed in 0.111 s. The per-tick cache clone is gone. Requests still classify connected binaries eagerly, process at most four background misses and retry transient failures on later ticks. Chose a 150 ms deadline and 256 KiB output cap per codesign child. Forty-six adapter tests cover output, timeouts, reaping and descriptor inheritance via controlled Linux processes. Actual macOS signing latency remains to be verified.
- Helper matching gate rejected per-pair normalization in 0.141 s and passed in 0.086 s. Index the helper sample once with byte windows and literal executable keys. A 10,000-name unrelated fixture did zero full string comparisons. First-match oracle cases include original order, both substring directions, Unicode, empty and short names. Shared prefixes or short strings may still require linear candidate scans.
- The grouping gate failed in 0.154 s, passed in 0.088 s. Pair visits for 16 entities over five ticks dropped from 600 to 120. Tests verify invalidation at compaction, graph samples, name changes, membership changes and ID wrap. Twenty-nine tests passed. The manual benchmark produced checksum 500. Clone checks flagged three duplicated fragments shared with an older benchmark. Both benchmark variants now share selection with an explicit bitset switch. The independent test oracle is unchanged.
- The FFI gate found 35 issues in 0.112 s and passed in 0.081 s. Twenty-three FFI cases include reader overlap while an effect is paused, exclusive teardown and recovery after interrupted commands. Rust workspace tests excluding unchanged MCP passed 277 cases. Verified 77 public functions, 78 exposed record and enum declarations and the UniFFI attributes against the base. The private lifecycle guard allows snapshots during history maintenance. Independent effects remain ordered and shutdown drains MCP before exclusive access. No change to public methods.

### #10 · A · macos/Sources

- `AppState.swift:2179–2244,2571–2578,3205,4490,4774` performs synchronous storage reads, decoding and volume metadata queries on the main actor. `StorageHygieneModels.swift:782–796` reads and decodes a cached report. High. Use a background worker with root and request identity, coalesce duplicate display reads, cancel on stop and newer scans, and schedule dependent inventory checks after actual publication. Preserve manual errors and stale display semantics.
- `DiagnosticsView.swift:493–499` reads a whole snapshot. `OperatorInsights.swift:131–158,206–226,308–316` repeatedly sorts every entity for three or five slots. Medium. Use narrow observed inputs and bounded stable top-k with tie tests.
- `AIAgentsView.swift:124–176,1125–1139,1162–1177` sorts grouped members again and rescans the last 24 histories per group. `Chau7View.swift:196–205,659–672,1508` sorts and formats history repeatedly in comparison controls. Medium. Project once per input change, retain stable order, nil-provider distinctions and exact timestamp semantics.

- `AppState.swift:5242–5263,5333–5360,5456–5471` runs history retrieval and comparison calls on the inherited main actor. `:1772,2686–2809,3112,5026–5112` also covers telemetry, persistence and on-demand inspect, lsof and sample. High. Use an off-main utility executor for blocking reads. Leave observable writes and owner checks isolated and keep existing order and cancellation.
- `ProcessActionController.swift:82–97,117–155,172–188,223–230` must retain serialized approval and mutation semantics. `ExportController.swift:57–82,116–145,650–708` builds exports and writes after native panel decisions. Separate computation from UI only where lifecycle and side effects can be verified.
- `StorageView.swift:6391–6393,6437–6439,6475–6476,9450–9488` repeatedly scans previous and baseline arrays per card. Medium. Build first-wins dictionaries once per dashboard and one resolved delta per card. `StorageView.swift:9170–9171` calls through to repeated path normalization at `AppState.swift:3564–3565,3588–3591` even if no moved paths exist. Keep recent moves and overflow rules intact.

### #10 · B–D · macos/Sources · diagnostics and storage cards

- The ranking gate rejected all three full sorts in 0.193 s. Synthetic failure and green run took under 0.08 s. Metrics and recommendations now keep three and five candidates respectively with input-stable ties. Scoring 1,024 entities invoked 1,024 metric calls. For 4,096 increasingly competitive rows the ranking used 12,282 and 20,465 comparisons. Six Swift tests passed with extracted bridge records, shimmed colors and Swift 6 warnings as errors.
- The storage growth gate caught repeated footprint scans in 0.147 s, passed in 0.154 s. Six portable Swift tests and seven adjacent checks passed. For 2,000 cards each previous and baseline row was visited once, with 1,999 previous and 1,000 fallback lookups and one formatted delta per card. No index if all deltas were supplied. Review confirmed zero, first-match, label, sign and overflow behavior. Swift parse, portable closure typecheck, diff and quality checks passed.

- Additional evidence for #10 on macOS. The utility-task gate found 19 calls in 0.098 s. One is the active-writer probe returned to the Trash operation. Keep it adjacent to the mutation. Put the 18 reads on serial utility executors, isolate long samples from history and fast reads, and suppress cancelled publications.
- `ExportController.swift:165–189,399–411,443–456` reparses two redacted JSON strings for support bundles. `AppState.swift:1657–1705` and `FleetService.swift:144` consume results synchronously. Keep error reporting and panel capture order synchronous. Avoid duplicate parsing and cancelled CSV rendering.

- Storage display guard red in 0.124 s on twelve sites and green in 0.138 s. Fifteen adjacent checks, nine portable tests and a mocked Swift 6 integration fixture passed. Display reads now coalesce, adopt resolved roots, validate poll generations, and verify inventory after publication. Scan completion, cancellation and ownership errors retain their own paths. The two updated native fixtures await actual UI publication.
- Chau7 guard caught four recomputations in 0.122 s, green with eight adjacent checks in 0.103 s. Build shared menus and a 24-sample sparkline on history or formatting context changes. The test read the menus 100 times for 4,096 inputs with 4,096 label calls and 24 counts. A Swift Observation probe passed same-count replacement. Review retained timestamps as picker values and distinguished rows by sequence.

- Bridge worker checks rejected the remaining 18 blocking reads in 0.112 s. A second negative control caught in-place history page sorting. Eleven adjacent gates including cancellation passed in 0.097 s. Separate serial queues handle long samples, inspection, history and telemetry. A Swift 6 test held sampling open while history completed and the main actor replaced a request. Pending reads skipped work and in-flight responses did not publish on stop. A second test verified independent destinations and optional success. Native calls that already started can finish. Approvals and the final pre-Trash probe remain ordered with the associated write.
- AI groups gate red in 0.107 s, green in 0.080 s. The last 24 sample totals were read once across 200 ranking changes. Five portable tests plus six adjacent cases verified owner/revision changes, missing providers, ties, zeros, duplicate timestamps, top-four selection and overflow. Only one scalar window is retained.
- Export guard red in 0.272 s, green in 0.099 s. Eight Swift tests plus two comparisons with the original code passed with stand-in panels. Restricted support bundle parses went from four to two. All three tiers produced identical standalone bytes and equivalent bundle and manifest values apart from creation times. Thirty-five CSV rows remained byte-identical. Cancelled CSV rendering dropped from one to zero. File completion and error returns remain synchronous.
- Swift source parsing, reachability, quality, per-commit and combined clone guards passed. Runtime clone fingerprints held at 51 for Swift. SwiftUI tests here used Linux fixtures. GitHub macOS integration is a separate pending check.

### #10 · A · site and release delivery

- `site/index.html:32,1004–1168` ships structured metadata and five dimensioned, lazy, asynchronously decoded screenshots. The existing page budget rejects executable scripts and missing image hints. Fixed gradients at `index.html:98–101`, `templates/shell.html:63–66` would need paint profiling before a design change. No component or JavaScript rendering loop. Build-time command-line tools are excluded.
- `infra/release-router/src/worker.js:27–88,92–105,130–135` streams response bytes, bounds header work and makes one origin request per miss. Protect against future buffering. Preserve the conditional cache-write wait for precise range and revalidation semantics and retain the original branch for failure recovery.

### #10 · B–D · release delivery and combined review

- A synthetic buffered Worker response was rejected in 0.132 s. All six site checks passed in 0.289 s. The offline Node test confirmed one origin read on a cold range request and zero on a warm range request with identical 206 bytes in 0.127 s. No production change needed here.
- The combined script suite discovered 436 tests with two Darwin skips and no failures. Rust formatting and strict Clippy for the Apple target passed with link declarations. Linux Rust checks passed 277 tests outside MCP. No MCP logic changed since the 348 passing #6 tests. The absolute code clone check measured 1.46% Rust and 0.94% Swift. Individual changed-line gates, full source comparison, reachability, whitespace and contracts passed. Real macOS timing, native UI tests and release integration remain distinct from these portable checks.

## Wave 4 · #15 · A · Rust adapters

- `rust/crates/aetower-core/src/adapters/signing.rs:19–24,49–69`, `adapters.rs:811,993` stores verdicts indefinitely by path, with an unlocked probe between lookup and insertion. High. Executable replacement can change eligibility for reputation checks. Bound entries and lifetime, key by observed file identity, coalesce concurrent misses outside the map lock. Keep connected priority, pass budget and retry semantics.
- `adapters/reputation.rs:17–24,93–98,125–136,169–179,224–232`, `adapters.rs:1192–1198` retains positive and unknown replies forever by path. High. Recheck identity before publication, bound retained results, expire unknown replies earlier, and keep the existing single worker, rate limit, credential revocation and no caching of transient failures. Filesystem work belongs outside the adapter lock.
- `adapters/version_cache.rs:8–68` already caps slots at 512, expires hits after 300 seconds and misses after 30 seconds, and shares in-flight initialization. Single-machine engine state has no remote tenant partition. Binary reputation configuration defines a credential boundary.

### #15 · A · Rust storage and diagnostics

- `aetower-mcp/src/reports/storage/jobs.rs:574–605,717–720,752–755,798–805,845–889,917–980` retains full results and finished handles forever. High. Separate active jobs from terminal responses under one reservation lock. Limit the terminal window to 32 entries, 64 MiB of result strings and 24 hours. Allow the latest result alone to exceed the byte budget to keep it retrievable. Sweep on completion, failure, cancellation and access. Never evict active or paused jobs. Keep unknown-ID errors intact and release retired objects outside the lock. Durable resume metadata is separate. `state_store.rs:164–225` ignores pruning errors and needs independent verification.
- `aetower-mcp/src/reports/export.rs:72–99`, `tools/runtime.rs:162–172` trigger independent persisted searches. `aetower-diagnostics/src/lib.rs:439–478,649–667` repeats decoding/redaction within one serialized store. Medium. Bound a parsed tail per store, validate identity after flush, invalidate on writes, replacement, compaction and clear. No stale return on read failure. Preserve the last four times the limit of valid input records per query, persisted-first deduplication and tie order.

- `aetower-mcp/src/reports/storage/cleanup.rs:74–80,3275–3329` caches missing taxonomy paths and transient failures forever and cannot distinguish some same-size replacements. Bound the cache, do not memoize missing paths or read failures, verify identity before and after the read and share concurrent misses.
- `storage/report.rs:873–1008,1373–1388` holds a one-entry summary over SQL, Git, capacity and active-holder status. `state_store.rs:3962–3988,5008–5024,5168–5236` uses live inputs that can change without generation changes. High. Keep raw aggregation coalesced, bound age, refresh live safety annotations, preserve the pre-mutation writer check.
- `reports/persistence.rs:134–171,293,494,564,646–658,714–731` misses risk inputs including age, label and run-at-load when caching a whole response. Refresh risk inputs on each read and coalesce the expensive signature work by identity.
- `reports/repository_scorecard.rs:356–378,427–440,714–775` accepts stale entries after one day through day 14 but leaves retired per-commit files on disk and writes in place. Bound owned cache files, check identity, publish atomically and coalesce matching requests while honoring explicit refresh.

### #15 · B–D · Rust adapters and job retention

- Eleven signing guard reports in 0.098 s, green in 0.104 s. The per-engine cache holds 512 identities (device, inode, size, high-resolution modification and change time), with five-minute absolute expiry. Ten callers shared one probe and consumed one budget unit. Completed entries retire in completion order. If all slots are pending, distinct additional probes are uncached. Failed and changed files retry next pass.
- Reputation guard caught three real issues in 0.110 s, green with synthetic probes in 0.135 s. Reuse verified signing identities, recheck around hashing and before publication, and bound a per-engine LRU to 128 entries. Found verdicts expire in 24 hours, unknowns in one hour. No retained transport failure. Fifty-six adapter tests including ten reputation tests passed with controlled workers. Consent changes still retire cache and pending authorization. No live credentials or VirusTotal requests used.
- Job guard failed in 0.090 s on retained handles and unbounded results, green in 0.160 s with state guards. Eight Rust cases passed including ten simultaneous starts and expiry with live, paused and concurrently held jobs. The 32-result/64 MiB/24-hour terminal window uses result-string capacity, with the single newest exception described above. Reap finished handles outside the reservation lock. Active jobs, caller-held clones and metadata are outside that byte budget.
- Six discarded SQLite errors caught in 0.074 s, green in 0.160 s with state checks. Checkpoint and expiry commit together. Read-only resume selection still excludes stale rows, reporting unavailable or corrupt data without disclosing raw values. Three tests including injected deletion failure, rollback and successful retry passed.
- Taxonomy guard caught the unbounded map in 0.121 s and passed in 0.109 s. Shared file slots have 128 entries, 60-second absolute age, exact version checks and no cached load failures. Taxonomy files over 256 KiB are read without retention. Fifteen targeted MCP tests passed, including 1,000 missing paths with no retained slots, ten simultaneous reads with one load, replacement, cancellation and retention. Apple-target strict Clippy for core and MCP passed.

### #15 · A · macos/Sources

- `RepositoryProjectModels.swift:10–11,150–173,797–851` stores provider statuses in repository-projects-v1.json without account scope. `AppState.swift:4072–4077,4210–4215` reuses them before resolving credentials, and `RepositoryView.swift:1389,2120,3968` shows old snapshots. High. Exclude ephemeral statuses from durable project storage, sanitize old files without losing links or touching unsupported schemas, invalidate every affected window on credential changes, and filter stale editors and moved links. Keep submitted POST reservations until completion.
- `ProviderAuthModels.swift:225–239,328–346,429–432` can turn corrupt metadata into a fallback to any remaining manual token. High. Distinguish invalid metadata from a valid legacy absence. Retain the documented fallback from expired OAuth to a configured manual token. Invalidate provider caches on effective source changes.
- `AppState.swift:570–576,4275–4278,4317–4325,4491` and `RepositoryView.swift:1926,2244,3080` retain root-only detail and scorecard data. Add age and identity limits, invalidate on scan, relink or Trash, and retire late publications. Preserve cleanup and undo records.
- `AppState.swift:2687–2717,5131–5224,6521–6550` relies on PID alone. High. Track launch identity and purge reused PID reports, errors and timestamps. `:741–745,1253–1258,1366–1371,6161–6186` retains expired notification cooldowns. Prune while preserving live suppression.
- `StorageHygieneModels.swift:717` can trap on duplicate cached repository roots. Reject ambiguous input for verification. Preserve intentional stale previews, versioned settings read and backup policies, and project schema guards.

### #15 · B–D · Rust report caches

- The diagnostics gate failed in 0.122 s, green in 0.107 s. One verified and redacted tail per store, five-second maximum age, 4,096 rows and 4 MiB payload. Larger requests still return all requested data without retention. Ten simultaneous callers shared one scan. Appends, compaction, expiry, partial reads, replacement with the same timestamp and separate stores are covered by 27 total diagnostics tests. Non-Unix reads always reparse.
- The persistence gate caught whole-report reuse in 0.097 s, green in 0.090 s. Each scan now refreshes age, label and run-at-load state while preserving the original public fingerprint. Only verified program signatures are reused across scans. Tests cross the seven-day boundary at an unchanged key and retry an unknown signature on the next scan.
- Three scorecard issues in 0.119 s, green in 0.143 s. Keep 64 active slots and 64 owned v1 JSON files per directory, at most 64 MiB apiece. Distinct overflow requests run without retention. Writers atomically rename an exclusive sibling after rechecking the file generation. Preserve one-day freshness and 14-day hard expiry. Twenty-four offline scorecard tests cover overlapping refresh, invalid identity and unrelated-file protection.
- The index section guard failed in 0.115 s, green in 0.125 s. Cap one completed aggregation at 30 seconds, include current free and available space, and reapply active-holder safeguards to fresh rows on every hit. Concurrent misses run independently across keys. The first combined run found one failed assertion because the synthetic path under a local Git marker was correctly ineligible for cleanup. Changed the fixture path only. All five memo tests and the complete 370-test MCP rerun passed.
- The remaining Rust workspace passed 292 tests. Strict Apple-target Clippy and Rust formatting passed, 459 scripts ran with two Darwin skips. Reviewed late callbacks, mutation ordering, error propagation, output and schema stability. Real signing, file locking on APFS and user-volume timing require a macOS run.

### #15 · A · release delivery

- `site/index.html:975–996` and `site/templates/shell.html:537` link to mutable installer aliases. `infra/release-router/src/worker.js:30–47,65–76` trusts the Cache API to resolve conditional requests. It supports ordinary Range and If-None-Match/If-Modified-Since, but can ignore If-Range, If-Match and If-Unmodified-Since. High. A stale validator could resume an installer with bytes from a newer release. Require a matching strong validator for partial resume. Bypass shared caching for origin preconditions the cache cannot honor. Preserve exact streamed bytes, ordinary range hits, conditional revalidation and the public origin header allowlist.
- The release router uses public URL keys including the query, strips visitor credentials from origin and storage, and stores only successful whole responses. Do not retain response streams or share them between Worker invocations. Static pages have no signed-in client or service worker. Validate alias and versioned cache headers in release tooling without deploying.

### #15 · B–D · projects, providers and process identity

- Project persistence failed three checks in 0.186 s. Four recovery checks passed in 0.111 s and 12 Swift cases passed. Supported project envelopes lose volatile account statuses on migration while retaining links and unknown fields. Neither provider status is persisted again.
- Invalid credential selection failed in 0.110 s. Eight checks passed in 0.137 s. Tested 14 Swift cases and a 26-case suite including OAuth, manual fallback, drafts and Keychain failures. An active but unavailable OAuth credential fails closed. Expired OAuth may fall back to a valid explicit manual token.
- The process gate failed three checks in 0.137 s. Twelve guards passed in 0.083 s. Five cache, two queue and five isolated AppState tests cover PID reuse and unavailable identity. Compare native start microseconds before and after the background read, recheck slower operations and fall back to the snapshot only where access is restricted. Maintain the two-pass grace for missing rows. Retire expired cooldowns.
- Six credential authority checks failed in 0.289 s, nine passed in 0.351 s. Per-provider weak subscriptions and a 60-second expiry margin fence reads, actions and publication. Clear shared status and error maps when the authority changes, including in other live windows. Keep existing POST reservations until completion. Twenty-three portable Swift cases include two isolated windows, stale callbacks and stale drafts. This harness uses an in-memory secret store, extracted AppState methods and a Linux Observation linker workaround.
- Duplicate storage identities failed four checks in 0.170 s. Negative control in 0.088 s, green in 0.107 s. Nine isolated Swift cases include old or future schema previews, duplicate roots, last-good cache preservation and first-size-zero growth. Reject ambiguous persisted identities and safely join live report rows.
- A delayed macOS job on [#149](https://github.com/schiste/Aetower/actions/runs/52435058963) reached Swift compilation and rejected a UserDefaults capture in a credential test teardown. A guard reproduced all three suite captures in 0.106 s. Capture only the suite name in XCTest callbacks. Negative control in 0.087 s, green in 0.142 s. Swift 6.2.1 rejected the original sending closure and accepted the corrected helpers. Isolated checks verified removal of each intended suite and 26 provider tests passed. A native macOS rerun is still needed.

### #15 · B–D · repository reads and release delivery

- The path-only reuse guard failed in 0.139 s. The gate and negative control passed in 0.100 s. Bound the observed payloads to 64 settled results, five minutes for a detail, one hour for a scorecard, one minute for errors. Active request ownership is separate. A new inventory invalidates detail and a changed identity invalidates both kinds. Project edits and Trash remove affected entries and revoke late publishers. An expiry triggers a reload of visible detail, without a retry loop for failures. Five portable Swift tests include extracted AppState paths and a late failure after Trash.
- Origin preconditions and partial downloads failed the static check in 0.126 s and a real Worker fixture in 0.128 s. Green in 0.092 s and 0.138 s. Route If-Match and If-Unmodified-Since directly to origin. Require matching strong tags on If-Range partial responses. The 17 offline checks include stale release swaps, malformed and weak tags, full-byte fallback, disposal, ordinary range hits, alias headers and zero shared writes on precondition failures. No changes were deployed.
- On the combined tree 479 script tests ran with two Darwin-only skips. Rust formatting, strict Apple-target Clippy, Swift parsing, usage, reachability, quality and per-commit clone checks passed. Reviewed envelopes, cancellation ordering, failed storage reads, identity changes and streamed bytes. No external storage, URL, wire or SDK changes. Native Swift and live edge behavior require separate confirmation.

## Verification status

Checked boxes record completion of the four scoped steps. They do not assign grades. Some GitHub Actions macOS jobs remain queued. Local tests use portable fixtures where platform APIs are unavailable. The historical scorecard will be checked against the combined tree separately.

## Combined-tree review · 23dbf19

### #15 follow-up · A

- `macos/Sources/AetowerUI/AppState.swift:1994–2000,2103–2117,2780–2808` couples PID cleanup to a sampled payload and operator refresh landing on the same tick. Medium. Ensure an operator pass can request a current evaluator payload even at differing cadences.
- `macos/Sources/AetowerUI/RepositoryReadWindow.swift:60–66` and `AppState.swift:4486–4497` can evict an open detail during a large bulk scorecard operation. Medium. Notify the active view on eviction as on expiry and avoid restarting a pending request.

### Native boundary review · A · historical safety finding 11

- `rust/crates/aetower-persistence/src/lib.rs:16–25` and `aetower-mcp/src/reports/storage/report.rs:4921,4944–4948` use a lossy pathname or leave syscall output validity implicit. Medium. Pass native bytes, check error and width before using a result. Strict Linux Clippy also fails the same-width cast and two unconditional Darwin constants at `storage/events.rs:6–7`.
- `aetower-mcp/src/reports/storage/events.rs:163–320,350–383` bounds accepted paths only. High. Account for discarded entries, bound array reads, retain the cursor when truncated, record uncertain paths for refresh and release the stream before its borrowed state. The stream is on the polling thread, so the historical concurrency suspicion is unproven.
- The all-target manifest is reproduced with `python3 -B -m unittest scripts.tests.test_unsafe_boundaries` on this base plus the guard. It found 101 unsafe blocks without local justification across 14 files in 0.281 s. Assess each block's preconditions, initialization and ownership including inactive targets. Require compiler enforcement alongside the fast source check.

### #15 follow-up · B–D

- Both baseline cases failed in 0.093 s. Negative controls took 0.104 s and the guards passed in 0.128 s. Defer a pending sweep until the next fresh payload. Retain the last selected successful detail within 64 slots. Twenty isolated Swift cases include 192 scorecards, failed replacement, original expiry and 61 out-of-phase ticks. The exact follow-up tree passed 482 script checks including two skips. Reviewed cancellation, unrelated cache entries and the absence of new network reads.

### Native boundary review · manifest continued

Paths relative to `rust/crates` at `23dbf19`. These lines are the initial guard output, grouped by the invariant to enforce.

- `aetower-collector/src/lib.rs:1118,1160,1223,1270,1303,1327,1336,1347,1417,1432,1481,1580,1589,1608,1725,1735,1745,1755,1776,1805,1822,1844,1895,1901,1908,1915,1917,1925,1936,1943,1947,2306,2312,2319,2326,2328,2334,2342`. High. Correct the vm_size_t output width, bound C string reads, match Objective-C calling conventions and share registry ownership.
- `aetower-gpu/src/lib.rs:60,66,75,93,95,102,110,151,158,170,182,194` and `aetower-sensors/src/platform.rs:76,156,173`. High. Validate runtime property types, SMC key shape, output size and port lifetime.
- `aetower-core/src/adapters/version.rs:26,42,52,63,68,79,80,84,85,91` and `aetower-mcp/src/reports/process.rs:265,291`, `process/inspection.rs:388,409`, `process/resources.rs:196,213`. Medium. Make Create Rule ownership explicit. Validate native byte counts, use the Darwin descriptor ABI and retain error handling for process probes.
- `aetower-mcp/src/transport.rs:76,232,238,830,886` and `transport/proxy_events.rs:31,36,37,61,105,106`. Medium. Establish descriptor ownership and syscall buffer lengths. `reports/storage/tests/mod.rs:26,35` and `aetower-mcp/tests/live_db_perf.rs:65` modify the environment while other threads can read it. High. Use scoped test inputs or child-process environment setup.
- `scripts/ci-local.sh:456,468–469,667`. The targeted test command omitted the serial option. Neither targeted nor full Clippy checked native documentation. Align the paths and test both.

### Native boundary review · B–D

- The gate found 101 sites in 0.281 s. The additional test-environment and stream rules failed in 0.311 s, the Clippy wiring check in 0.185 s and the fan preflight check in 0.118 s. Six tests now pass in 0.521 s. Both compiler targets enforce the unsafe-block lint. The source guard covers inactive branches. There are 93 remaining unsafe blocks, including tests.
- Mach page size now has a pointer-sized out-parameter. Processor, IOKit and Core Foundation handles have bounded lifetimes and typed value checks. The storage callback consumes at most 1,024 entries even with invalid paths, records unknown coverage and stops before releasing its state. An extracted callback test and nine isolated sensor cases passed. At `aetower-sensors/src/platform.rs:361–415` validate the one-digit fan ID, RPM, both key layouts and rollback command before requesting forced mode. Injected failures verify both rollback outcomes. No live hardware writes.
- Native process reads check returned byte counts, storage queries preserve raw paths, and ledger overrides are thread-local. The optional ignored database harness sets HOME only at process creation. Verified 27 Core Foundation version fixtures, two registry fixtures and cross-thread isolation. No live database was opened.
- 372 MCP library tests and 293 other Rust tests passed. Seven manual cases were ignored. Strict Linux and Apple-target Clippy and formatting passed. The 487-check script run before the last sensor assertion had two Darwin-only skips. Reviewed cancellation and callback lifetimes, public outputs, descriptor ownership, partial writes and error reporting. Actual Apple frameworks and hardware need a native job.

## Combined-tree review · operator authorization · historical finding 6

### A · manifest and reviewed transition

- `rust/crates/aetower-ffi/src/lib.rs:1917–1933` forwards a legacy request to `aetower-mcp/src/reports/process/process_action.rs:17–25,269–288`. The latter reads an elevation flag and identities from a reason envelope. High. Keep the signature and v1 envelope intact. Treat identity fields as reject-only constraints and the flag as requested retry scope. Approval must come from the operator.
- `aetower-mcp/src/lib.rs:1109–1115`, `tools/process.rs:191–239` and `reports/process/process_action.rs:46–65,106–107,140–156,571–659`. Confirmation was optional outside MCP and checks preceded a potentially long dialog. High. The planner reviewed this transition. Preview is advisory. MCP execution first consumes its existing one-use server token. Both transports derive the current plan and stable identities, reject mismatches, then require native confirmation including effective priority and requested retry scope. Only an accepted non-serializable single-use grant can dispatch. Revalidate after confirmation and before each privileged retry. Denial, expiry, an unreadable snapshot or identity or plan drift aborts the dispatch. Tests use a compile-time-only confirmer for isolated disposable children.
- `macos/Sources/AetowerUI/ProcessActionController.swift:80–96,117–150,172–196,223–241` uses utility priority on tasks inheriting MainActor, which can block the UI while waiting for the dialog. High. Move bridge calls off the main actor, reserve synchronous per-PID ownership and retire stale replies. Keep the new action ID on undo at `ProcessOperatorPanel.swift:441–462` and preserve wire fields.

### Operator authorization · B–D · Rust

- The gate failed in 0.091 s on optional confirmation and envelope-derived authority. The negative controls, consent and native guards passed in 0.324 s. No schema or export changes. The existing MCP token is still consumed before confirmation. The legacy FFI request can request a retry, but only native consent creates a single-use in-memory grant. Dry runs never grant execution.
- Recheck the expanded plan, effective arguments, expected target set, new snapshot, live path and native sub-second start on macOS after consent and at retry boundaries. Dialog timeout is 120 seconds. Truncate command diagnostics only at a UTF-8 boundary. Confirmation uses generated action fields with no user-supplied prose.
- Twenty-two targeted tests passed including denial of elevated retry, post-confirmation identity change, expiry, tree drift, disposable-child verification and UTF-8 truncation. Both strict platform lint runs passed. Script checks ran 490 tests with two Darwin skips. Reviewed diagnostics, authority, retries and denied actions. Native operator and administrator dialogs were not exercised. External PID-based commands cannot provide atomic process identity binding throughout an operating-system administrator prompt.

### Operator authorization · follow-up

- At `a19adc1`, `process_action.rs:57–59,125–145` captured the original priority before confirmation. Medium. A change while the dialog was open would give Undo an obsolete value. Read state after consent, check current visibility and keep that one sample for the report, verification and all retries. Preserve the earlier sample for preview only.

- The stale-baseline rule failed in 0.089 s. The complete consent and native guards passed in 0.663 s. All 23 targeted process tests passed, including a simulated change from nice 3 to 6, visibility loss and refusal of expired approval. Apple-target strict Clippy and quality checks passed. Launch paths involving symlinks still need native validation.

### Operator authorization · B–D · macOS

- The gate failed 14 requirements in 0.144 s and rejected an inherited-actor fixture in 0.164 s. Reserve by PID before starting work. Separate serial utility workers perform preview, execution and history operations. Keep a submitted request reserved until it actually returns, suppress late updates after stop, clear cancelled preview indicators and schedule the snapshot pulse after settlement.
- Nine isolated Swift 6 cases passed with a fake bridge, including an AppState refresh pulse delayed through a 500 ms simulated dialog. They include a deliberately held confirmation, overlapping snapshots of history, stale replies, failure followed by retry and undo using a new action ID. Reviewed the original JSON fields, cancellation and ownership. The Rust MCP rerun passed all 375 tests before the additional Undo regression test. Script checks ran 492 cases with two platform skips.

### #2 follow-up · A · Git subprocesses

- The delayed macOS run on [#163](https://github.com/schiste/Aetower/actions/runs/52437244818) returned 0 of 4,096 expected ignored paths at `aetower-mcp/src/reports/storage/repo.rs:2022`. That PR was replaced, but `reports/command.rs:69–106` still sleeps 2 ms on every stalled nonblocking exchange. High. Reproduce the 650 ms budget failure with constrained Unix socket buffers and replace the fixed sleep with deadline-bounded readiness waiting. Preserve full-duplex draining, existing timeout, reaping and output limits.

### #2 follow-up · B–D · Git subprocesses

- The source check failed in 0.131 s. A standalone harness running Git with a 2 KiB send-buffer request and per-line flushing reproduced the timeout at 650.34 ms. Use poll to wait for either stream to be readable or standard input to accept another write. Sleep only when all streams have closed and only child exit remains. Process ownership, the 16 MiB ceiling per output and the original deadline are unchanged.
- Under identical constraints, ten Git trials returned all 588,714 bytes from 4,096 paths in 8.20–13.02 ms. The committed small-buffer test uses a line-flushing process. Six targeted Rust cases cover input backpressure, simultaneous output, continuous output and child termination. The 13 adjacent source checks passed in 0.256 s and 494 scripts ran with two Darwin skips. Strict Apple-target Clippy and the quality guard passed. Reviewed EINTR, hangup handling and child teardown. A native rerun is still needed.

- The complete MCP rerun passed 377 tests. Strict Linux Clippy also passed.

### Release follow-up · A · Installer reuse

- `scripts/release-public-preview.sh:105–135` calls `release-candidate.sh:73–79` → `release.sh:29–56` then repeats installer generation, cask, source and notices. High. Each repeated DMG/PKG can resubmit to Apple at `package-macos-dmg.sh:130` and `package-macos-pkg.sh:101`. Keep one producer per artifact and let preparation consume complete files without signing again.
- `release.sh:39–47` normally auto-skips PKG if no identity is set. High. A selected public installer must fail closed even with a stale file present. Keep standalone auto selection, explicit public flags across candidate environment reloads and the matrix checks at `verify-sparkle-distribution-matrix.sh:145,256,286`. Exercise with isolated tools only.

### Release follow-up · B–D · Installer reuse

- The gate detected duplicate producers in 0.249 s. An isolated run showed six redundant invocations and accepted a stale PKG without an installer identity. A second red fixture caught four mixed or corrupted archive cases. The public wrapper now delegates all eight producers to one build, or none when preparing. It validates the selected artifacts, immutable ZIP and source aliases, and both source checksums before staging. Standalone automatic selection and local test flags remain available.
- Ten current tests passed in 0.707 s. ShellCheck 0.11.0 at warning level, POSIX syntax and the quality guard passed. The full script suite ran 504 cases with two Darwin skips. Reviewed early exits, flag precedence, default paths and matrix failures. No credentials, real signing or deployment used. The existing hardcoded app path in the downstream payload script still needs alignment for custom directories.

### Release follow-up · A · Shared paths, metadata and cleanup

- `scripts/package-macos-pkg.sh:15–37`, `package-macos-dmg.sh:15–22` and `generate-homebrew-cask.sh:13–20` duplicate version reads with inconsistent empty-field handling. High. Read and check the same bundle metadata before any producer uses it.
- `package-macos.sh:12,49–51,190,297` accepts a distribution directory yet writes to fixed paths. `prepare-release-payload.sh:11–24,46–53,69–97` reads a different bundle after staging begins. High. Verify app identity and version before staging. Constrain replacement to named products and require the matrix and payload to agree.
- `scripts/ci-local.sh:302`, `package-macos.sh:104` and `quality-package-smoke.sh:20` implement different deletion retries. Medium. Use one scoped helper preserving smoke's single attempt. Exercise retry limits, broken symlinks, refusal of unsafe roots and propagation of failed restoration.

### Release follow-up · A · Source and smoke products

- `generate-source-archive.sh:16,38–51` discards the entire output directory, masks archive failures in a pipeline, publishes absolute local paths and ignores the selected distribution directory. High. Generate the immutable archive and its alias in scratch space, check both commands and publish only four named source products. `prepare-release-payload.sh:46,110–113` must overlay just those four names and preserve mirrored history.
- `smoke-package.sh:5,34–36` and `quality-package-smoke.sh:5–6,84–88` verify or restore `dist` while a packaging override can now build elsewhere. High. Keep smoke isolated to its established products so a green check cannot refer to an older app. Confirm with a fake packager.

### Release follow-up · B–D · Shared paths, metadata and cleanup

- The metadata check failed in 0.397 s on three readers, the path check in 0.111 s on fixed paths, and cleanup in 0.010 s on three separate implementations. The shared reader validates both version fields once even with two installers. The build refuses conflicting replacement targets and Applications directories, including resolved aliases. The payload checks overlaps, installer selection, ZIP and bundle identity before mirroring. The smoke fixture first reproduced a rebuild against the wrong app. Both entry paths now pass their fixed product names explicitly.
- Five metadata tests, 28 adjacent release checks and five bounded cleanup and smoke tests passed. Exact snapshots ran 509 and 515 script tests respectively, each with two platform skips. Reviewed early exits inside shell conditionals, dangling links and fixture-only cleanup. The single-attempt smoke cache now checks each failed restore command. ShellCheck at warning severity passed on every shell script and both hooks. Source archive work is tracked separately below.

### Release follow-up · B–D · Corresponding source

- Four diagnostics in 0.115 s. A disposable Git fixture confirmed apparent success on partial archive output and loss of unrelated files. The generator now separates archiving and compression, stages beside the targets and replaces only named artifacts. Manifests use basenames. Staging requires the matching bundle even without installers and overlays only the current versioned and latest source archives and both checksums.
- The guard and its negative control passed in 0.114 s. All 37 targeted cases passed, including three distinct failure injections preserving old files and historical releases. Reviewed quoting, alias safety, cleanup on signal and portable checksums. ShellCheck and POSIX syntax passed. Renames are atomic per file. A process killed between renames may leave a mixed set which preview validation rejects.

### Release follow-up · A · Source attribution and upstream license texts

- `README.md:166–170`, `rust/Cargo.toml:30` and `package-macos.sh:252–253` declare AGPL-3.0-only and the contributor notice. Medium. Map first-party sources to these terms, respecting upstream and generated boundaries.
- `scripts/generate-third-party-notices.sh:32–62,107–132` reports metadata only. High. The locked full graph contains 226 registry packages. The arm64 macOS graph has 182, ten without a top-level license text (eight UniFFI and two objc2 packages). Use checked release sources, pin missing upstream files by revision, reject unreviewed gaps and retain the full inventory. The objc2 project flags Apple SDK licensing questions that need legal review.
- `scripts/package-macos.sh:208–216,270–272` and `release.sh:31–66` generate notices after signing. High. Generate once before sealing resources and check that the public copy matches. Update `scripts/smoke-package.sh:34–50` and `quality-package-smoke.sh:36–74` so cache hits also exercise the new contents.

### Release follow-up · B–D · Pinned upstream notices

- The offline fixture failed on all three missing files in 0.002 s. Verified the source bytes against the original Git blob IDs on the Sparkle revision in Package.resolved and the UniFFI and objc2 revisions recorded by Cargo. The checked-in copies preserve each text with trailing whitespace normalized. Both digest and Sparkle revision checks passed in 0.004 s. These files supply notices outside the individual package archives.

### Release follow-up · B–D · Notice generation, bundling and reuse

- The generator tests first failed on missing texts and replacement of a good file. An attribution-only file also failed the new coverage check. The new renderer consumes locked Cargo metadata and SwiftPM pins, groups identical notices and aborts on an unreviewed gap. Both real offline builds produced 462,561 identical bytes, 134 text groups, no home or workspace paths and zero unknown registry license fields. Cache inputs include all locked notices, the project license and the renderer.
- The package gate caught late or duplicate production in 0.099 s. One generation now supplies both the external notice and the app resource before signing. Smoke checks also read a restored app. `release-public-preview.sh:152` previously allowed the external copy to change after signing. The reuse fixture exposed two errors in 1.128 s. It now requires matching bundled bytes. The release guide reflects actual execution order.
- REUSE annotations use existing first-party terms. Static controls catch missing and conflicting assignments and exclude three generated bindings and the Aethyme wrapper with unresolved provenance. See `OPEN_SOURCE.md`. The offline attribution test passed against the index. The combined suite ran 539 cases with two Darwin skips. ShellCheck and diff review passed. This is engineering evidence only. No signing, redistribution or legal certification was performed.

### CI follow-up · A · Dependency checks and test entry points

- `scripts/ci-local.sh:662–668` suppresses an undocumented optional advisory and diverges from `deny.toml:4–9`. High. Derive audit arguments only from reasoned entries, while retaining the blocking cargo-deny check and its database refresh in `.github/workflows/quality.yml:107–121`.
- `scripts/install-hooks.sh:6–40` changes the hook path before detecting missing prerequisites and omits the policy executable, Node and toolchain probes. Medium. Check the real toolchain before setup. `README.md:93–116` and `docs/local-ci.md:168–213` must explain the actual serial test schedule.
- `.github/workflows/clones.yml:5–13` reserves a macOS worker for portable text comparisons and installs a floating Homebrew release. Medium. Pin the tool and transitive platform packages by integrity, run both existing checks on Linux and verify the same thresholds and PR base. At the last check, 138 macOS quality jobs were queued with two active. Do not cancel or relax checks.

### CI follow-up · B–D · Dependency checks and test entry points

- The duplication workflow control caught the macOS and floating install in 0.003 s. Installed the exact lock with lifecycle scripts disabled and reproduced 1.39% production Rust and 0.93% Swift on Linux. Both languages retained the additions and fingerprint gates. The installer fixture failed eight checks in 0.195 s and now verifies all tools before writing, with pin drift hints. No real hooks were changed.
- The policy check failed in 0.115 s and the mock audit caught both wrong IDs. The optional local check now rejects malformed entries or missing rationales and passes argument pairs from the reviewed policy. CI continues to fetch a current database and require the blocking dependency preflight. Reviewed shell argument boundaries, exit propagation and the two documented exceptions. Six setup tests and five dependency tests passed, with 549 total script cases and two macOS skips. These tests use mock policy executables. ShellCheck and diff review passed.

### CI follow-up · A · Coverage evidence

- `.github/workflows/quality.yml:153–158`, `scripts/test-rust-workspace.sh:10–16` and `scripts/ci-local.sh:492–532` execute tests without measuring which lines run. Medium. Report portable Rust and native Swift coverage in a separate read-only workflow and keep the mandatory uninstrumented timing gates. Filter out dependencies and generated Swift bindings, require measured lines, isolate raw profiles by run and report the limitations of inline Rust tests. A percentage alone cannot establish correctness.

### CI follow-up · B–D · Measured coverage

- Fixtures rejected missing tooling, non-test artifacts, duplicate or empty measurements, invalid line counts and uninstrumented targets. The read-only workflow runs on demand or on tags. Its independent instrumented jobs cannot affect the normal benchmark timing gate. Reviewed test subprocess status, cold profile directories and summary denominators.
- On Linux, placing the temporary workspace inside the Git checkout tripped two storage safety fixtures. The focused rerun outside the worktree passed and the complete instrumented run passed 669 tests including 377 MCP, with eight manual cases ignored. LLVM measured 50,909 of 66,544 lines (76.50%). Dedicated tests are excluded, inline tests remain included, and macOS-only bodies are absent. CLI measured 101/790 and FFI 1,574/3,186. These are concrete gaps. A SwiftPM fixture exercised the reporter with real LLVM export. The app itself still needs macOS measurement.
- Full scripting checks ran 559 cases with two Darwin skips. The first three Linux duplication jobs [244](https://github.com/schiste/Aetower/pull/244), [245](https://github.com/schiste/Aetower/pull/245) and [246](https://github.com/schiste/Aetower/pull/246) passed on GitHub. Another delayed macOS result for #137 had the same UserDefaults capture corrected by #221. The actual pinned cargo-deny 0.19.0 passed after database refresh, with four yanked dependency warnings to address next.

### Supply-chain follow-up · A · Yanked releases

- Fresh registry checks identified yanked versions at `rust/Cargo.lock:1391` (serde and its paired core and derive 1.0.229) and `:2205` (yoke-derive 0.8.3). High. `deny.toml:4` left them at warning severity. Require current, non-yanked packages, then update only the affected patch versions. Re-run serialization compatibility, workspace tests, bridge type checks, upstream notice generation and the real advisory policy. Keep the two existing, independently reasoned exceptions.

### Supply-chain follow-up · B–D · Yanked releases

- Cargo-deny 0.19.0 rejected all four previously warned packages in 1.435 s. Only four versions and their checksums changed. The serde trio is now 1.0.230 and yoke-derive is 0.8.4. No exception was added. The final offline preflight passed in 1.039 s with the refreshed database, retaining five duplicate-version warnings. A concurrent build can slow the policy check (2.397 s observed). The configuration guard took 0.003 s.
- All 377 MCP and 293 remaining Rust tests passed including legacy bincode and migration fixtures. Both strict Clippy targets passed. The full script suite ran 560 cases with two Darwin skips. The regenerated notice inventory changed only package versions. Reviewed lockfile dependencies and preserved on-disk and public representations. No source APIs changed.

### Documentation follow-up · A · MCP reference

- `rust/crates/aetower-mcp/src/tools/descriptors/tests/mod.rs:11–87` covers selected fields. `scripts/validate-public-claims.py:221–243` checks only total tool count. High. Assert full read-only and operator-enabled registry equality in Rust, then use an offline gate comparing generated Markdown and FAQ against the same schemas.
- `docs/mcp-tools.md:1488,1501,1514,1526,1542,1554` has six stale storage descriptions and 26 missing argument rows. High. Add five refresh fields each to hygiene, actions and items page, six including limit to overview, four excluding dirty paths to repository detail, and throttle hint to deep scan. `scripts/generate-mcp-tools-doc.py:89–107` omits array item types and bounds. Generate complete advertised parameters and distinguish runtime defaults.
- `docs/local-mcp.md:9–49,66–82,104–125` lists only 31 tools and omits the storage family. Medium. Link to the reference, document proxy use and explain that deep scan starts or joins a job. `tools/descriptors.rs:437–445` advertises 8/120 but `tools/storage.rs:190–213,268–288` uses 5/80 when absent. Explicit forensic read mode on four views can trigger a synchronous walk. Preserve all wire schemas and behavior.

### Documentation follow-up · A · Architecture and shipped behavior

- `AADR.md:23,332,438` uses an older preview label and suggests memory-only history and a 250 MB ceiling. Medium. Reflect the eight current workspaces, seven-day SQLite policy from `aetower-core/src/engine.rs:73–86` and the real 24 MiB resident growth budget from `bench.rs:210–215,232`. The 512 MiB diagnostic threshold relates to history storage.
- `docs/module-breakdown.md:16–47,287,342,377,563–564` presents the original proposed layout and implementation slice next to current ownership. Medium. Map actual Cargo members and Swift package paths separately and label old proposals.
- `docs/download.md:24`, `docs/features.md:190–191` and `site/index.html:904,964` disagree on platform, command set or preview terminology. Medium. Derive controls from current shipping and CLI sources, preserving preview limitations and all existing links.

### Documentation follow-up · B–D · MCP and architecture

- The Rust registry test rejected a changed description in 0.226 s. Four descriptor cases passed and a separate print-only export exactly matched the fixture. The offline claims check caught stale Markdown and FAQ in 0.130 s and passed after regeneration in 0.081 s. The public reference now contains 161 parameter rows, up from 135. All 38 cached examples are unchanged. The public page covers 48 read-only tools and links to the approval flow for the guarded action. No tool ran to generate the reference.
- Reviewed the mode and default discrepancies separately from the contract fixture. Both visibility modes, array limits, required arguments and same-count mutations are covered. Strict Linux Clippy, rustfmt, 24 documentation and site cases and the pre-push guard passed. No new Rust clone fingerprints. The suite ran 564 script cases including two Darwin skips.
- Both architecture controls failed in 0.002 s before correction. They now cover all 22 Cargo workspace members, checked paths, SQLite retention wording and actual performance thresholds. The original implementation proposal has a separate heading. The size of the stored database and growth in process memory are documented separately.

- [PR #254](https://github.com/schiste/Aetower/pull/254) caught seven stale public claims in 0.102 s. Five checks passed in 0.099 s after updating the Apple silicon requirement, all fourteen command verbs, preview label and descriptions of outbound traffic. Thirty adjacent tests included an isolated 35-page render. The script suite ran 571 cases with two Darwin skips. Eighteen claims passed locally, with the unstaged distribution and appcast skipped. No site or release was published.

### Historical finding 15 · Storage ownership · A · Native discovery and design

- `rust/crates/aetower-mcp/src/reports/storage/cleanup.rs:1260–1853` holds one 594-line ordered decision. High impact if a rule moves ahead of a more specific one. The planner approved lazy, private first-match stages over borrowed facts. Preserve plugin precedence, AI/offline handling for non-regular objects and all existing rule fields. Retain the independent path and action guards at lines 238–405.
- `rust/crates/aetower-mcp/src/reports/storage/state_store.rs:1448–1451,1663–1697` declares two job indexes twice, first before adding the legacy retry and lease columns. High impact. Reproduce opening a retained job and require a single declaration of each index after column installation. The existing check ends at the first test wrapper.
- `state_store.rs:911–1805` mixes installation with live queue and measurement operations. Medium. The planner approved a private schema module. Preserve current-version additive installation, immediate writer and version recheck on mismatch, rollback on failure and the timing of lazy backfill. Retain the parent test hook. Keep schema, claims and SQL read-budget checks tied to the actual SQL.

### Storage ownership · B–D · Legacy measurement jobs

- The expanded check failed in 0.006 s on both duplicate index names. The SQLite fixture independently failed with `no such column: next_attempt_millis`. Removed just the premature pair. The root index and additive defaults are unchanged. Both static cases passed in 0.003 s. All three native migration cases passed, including repeated opens with the retained row forced through each index, fresh/upgrade parity and rollback.

### Storage ownership · A · Page reads

- `macos/Sources/AetowerUI/AppState.swift:317–333,619–628,776–780,1114–1117,4595–4682` shares a page across requests with different roots or limits. Medium. The planner approved one observable pager per owner. Use report, roots, offset, limit and ordering as the key. Coalesce only active or successful identical requests. Invalidate before cancel on stop, refresh or replacement. Retain the prior same-report page on failure and allow retry. Only the matching request may publish.

### Storage ownership · B–D · Installation and classification

- The ownership guard rejected the combined store in 0.002 s. Three migration cases, seven schema/growth checks and the public workflow assertions passed after extraction. The moved file revealed 3.04% duplication. Published and staging tables now expand the same compile-time column list with their distinct keys and suffixes preserved. All 55 original string literals matched byte for byte after expansion. Schema file duplication fell to 0.79%.
- The classifier guard rejected the 594-line coordinator in 0.109 s and rejects swapped app data and cache stages. Four new precedence fixtures passed on both versions. All 64 rule tuples matched. Seventeen focused native cases including cleanup authorization passed in isolated scratch storage. The full MCP run passed 383 tests with one manual case ignored. Strict Linux and Apple-target Rust analysis, formatting and the 575-case script suite passed with two Darwin skips. The schema-specific cases ran again after sharing columns. No read-before-lock change, error suppression or cleanup privilege change.

### Storage ownership · A · Explorer invalidation

- `macos/Sources/AetowerUI/StorageView.swift:142–148,321–347,641–657,1675–1719,7412–7647,7803–7863,9185–9218,11582–11762` reads search and paging state in a host responsible for unrelated cleanup and scan controls. Medium. The planner approved per-view observable browse state and child views that alone read the query. Keep focus shortcuts, server-page filtering, local moved-path filtering, applied sorting and page clamping. Keep destructive row actions in their existing owner.
- `StorageView.swift:6887–7411,7723–7802,11521–11581` also handles map navigation and geometry. Medium. The approved next boundary is a child map with retained selection and expansion, lazy table content and a reveal callback.

### Historical finding 15 · Engine ownership · A · Publication and workers

- `rust/crates/aetower-core/src/engine.rs:891–896,1057–1061,1097–1122,1785–1814,2042–2051` reserves a sequence before building the snapshot. A capability edit between reservation and publication can make a later publication move backwards and drop the edited detail. High. The planner recommended assigning both the sequence and live capability list at the short publication lock. Use the same immutable snapshot for readers, diagnostics and persistence. Simulate an edit during collection deterministically.
- `engine.rs:699–704,800–1633,1635–1678,2424` starts six workers inline. A partial failure can leave accepted workers alive. High. The planner approved per-role constructors, immediate handle registration, rollback on startup unwind and explicit restart. Preserve wake-before-join, reputation teardown and generation fencing of the nonblocking marker.
- `engine.rs:839–1222` mixes tick collection and deferred persistence. Medium. Retain the newest deferred snapshot and first busy timestamp. On recovery flush once before handling the new snapshot. Avoid holding state during SQLite work or waits.

### Engine ownership · B–D · Snapshot publication

- The guard caught early reservation in 0.003 s. The collection tick now commits current capabilities and a new sequence together, then releases the retired snapshot after unlocking. A deterministic test crosses collection with two capability edits. It checks ordered reads, unchanged snapshots already handed to consumers and exact object identity. The guard passed three cases in 0.005 s and the core library passed 102 tests. Both strict Clippy targets passed. No lock is held while building rollups, emitting diagnostics or accessing SQLite.
- Final native storage recheck after sharing columns passed 383 MCP tests with one manual case ignored. The exact commit archive ran 575 script cases with two Darwin skips. Per-commit duplication checks added no fingerprints.

### Engine ownership · B–D · Startup

- The gate failed in 0.114 s on inline worker loops. It now covers the six distinct roles, installation order, cancellation and wake-before-join. Twenty-one adjacent checks passed. The coordinator registers handles immediately. A failure during startup stops those already installed and propagates the original panic. Synthetic fourth-spawn failure and duplicate-start tests passed five extra parallel repetitions. All 104 core and six pipeline tests passed including an isolated rerun for the Unix-socket case. Work bodies, normal shutdown, marker ingestion and drop behavior matched the prior implementation. The exact branch snapshot ran 581 script cases including two Darwin skips.
- [#255](https://github.com/schiste/Aetower/pull/255), [#256](https://github.com/schiste/Aetower/pull/256) and [#257](https://github.com/schiste/Aetower/pull/257) cover the storage upgrade, private schema and ordered cleanup classifier.

### Storage ownership · B–D · Page and search

- The page ownership guard caught four issues in 0.131 s. The pager keys requests by report stamp, roots, offset, limit, sort key and direction. Same-report failures can retry, previous-root results are hidden before the next task starts, cancellation invalidates late work and the bridge queue owns both reading and decoding. Removed an internal offset field with no reader. All 47 adjacent script checks passed. A strict Swift 6.2.1 Linux fixture passed six pager tests, four model tests and a probe of observation, report changes and bridge arguments. Apple-only services were represented by stand-ins.
- The browse gate caught eager reads and the stamp-only task key before the change. Four Swift cases exercise per-window observation, search, server order and local filtering. The child signatures passed a Swift 6 check with a local SwiftUI substitute. The host retains destructive actions, shortcuts and moved-path ownership. Native rendering requires macOS.

### Explorer and collection · B–D · Map and deferred writes

- After tracking the moved files, the repository guard caught a repeated cold-data comparator. Both modes now call the existing artifact ordering with the same path tie-breaker. The exact Explorer snapshot ran 585 script cases with two Darwin skips.
- The map ownership guard caught ancestor reads in 0.006 s and the generic renderer capture in 0.007 s. Both grid functions are file-private so a concurrent Canvas closure does not capture the generic view. Six static map/browse cases passed. A Linux Swift 6 fixture passed two navigation and overflow tests plus five projection tests. The signature checks used a SwiftUI substitute. The table still opens first. Geometry, breadcrumbs and selection are isolated, one path lookup replaces two traversals and a direct index of projected bins replaces a redundant node dictionary. No change to cleanup authority or reveal commands. The quality guard reports advisory design-token warnings for the moved UI.
- The engine ownership check rejected the missing collection module before extraction. A fake writer verifies first contention time, newest retained snapshot, temporary absence of a store, queue depth and recovery before the current write. The SQLite sample guard drops before heartbeat emission. Thirty-six focused engine tests, 23 script checks, 299 workspace Rust tests outside MCP and both strict Clippy targets passed.

### Storage ownership · A · Estimate and drain policy

- `macos/Sources/AetowerUI/AppState.swift:90–115,2227–2235,2246–2307,2496–2561,2694–2742` interleaves estimate and drain decisions with job and journal effects. Medium. The planner approved pure typed decisions. Preserve the active journal reads, loading and verification state, quiet window of 45 seconds, CPU and thermal precedence, 30/75/120-second retry timings, diagnostics and poll scheduling.

### Storage ownership · B–D · Estimate and drain policy

- Separated time and host facts from the job, journal, polling and display effects. Kept both active journal reads. The quiet window uses a guarded subtraction to handle extreme future timestamps. Tests cover overlap of verification, missing facts, partial caches, stale paths and pressure, the exact 45-second boundary and retry delays. The two static checks and a portable Swift fixture with four policy tests and an owner probe passed. The script suite ran 592 cases with two Darwin skips. Swift source duplication checks found no new fingerprints.
- [#258](https://github.com/schiste/Aetower/pull/258) through [#263](https://github.com/schiste/Aetower/pull/263) cover publication, startup, paging, Explorer, maps and collection. The exact collection archive passed 590 script cases including two Darwin skips. The host files remain large. StorageView fell from 11,762 lines at the start of this pass to 10,578 and AppState from 7,054 to 6,816. Further separation needs native rendering and observation evidence. These figures do not establish an architecture grade.

### Historical finding 16 · A · History writer errors

- `rust/crates/aetower-persistence/src/lib.rs:555–566,1853–1916,1999–2034` loses SQLite sources in string replies. Worse, a later table error can leave earlier deletes committed. High. The planner approved typed private mutations and replies, a transaction per multi-table delete, and preserving operation text and public signatures. The prune count still covers snapshots and quarantine only. Keep the separately scheduled rollup window.
- `lib.rs:1600–1606,1857–1895` casts unsigned cutoffs and retention counts to signed values. High. SQLite treats a negative offset as zero, so an oversized limit can erase all rows. Validate before executing, retain minimum one and existing descending time/ID ties.
- `lib.rs:1844–1848,1914,1941–1946` resets the store counter during a clear even if later stores are already queued. High. Remove the reset and verify FIFO completion behind a held writer lock. Leave the first asynchronous error and flush barriers intact.

### History writer · B–D · Atomic mutations

- The static check reported six issues in 0.006 s. Four new tests failed on the original writer. Forced errors left table counts at (0, 1, 2) after prune and (0, 0, 2) after clear instead of (1, 1, 2). A later queued store wrapped the pending count to UInt64.max. A maximum retention request was accepted as a negative offset.
- The private channel now preserves the operation and original SQLite, range, enqueue or reply error until the existing string boundary. Clear and time pruning commit all their related deletes together. The second statement failure and last statement failure both roll back and permit retry. The accepted zero count still keeps one, resolving timestamp ties by newest ID. No change to public types, table names, policy scope or cancellation order.
- All 42 persistence tests, both strict Clippy targets, rustfmt, the source and patch clone gates and 594 script cases with two Darwin skips passed. Remaining public string errors are contract holds. This is a targeted change to the destructive path.

### Historical finding 17 · A · Byte display compatibility

- `rust/crates/aetower-core/src/engine.rs:2356` uses bytes below one MiB and two decimals at GiB. `src/adapters.rs:3730` uses KiB through GiB and one decimal. Medium. Route both through explicit IEC styles.
- `rust/crates/aetower-mcp/src/reports/storage/mod.rs:443` correctly uses Finder decimal sizes. `src/lib.rs:3062`, `aetower-ffi/src/lib.rs:2847` and `aetower-cli/src/table.rs:108` use the historical binary scale with KB labels at two, adaptive and one decimal respectively. Medium. Changing those strings silently could break consumers. Use a single private, dependency-free workspace formatter with named compatibility modes and exact boundary fixtures. Keep existing adapter signatures and numeric wire fields. No new public SDK exports.

### Byte display · B · Controls

- The formatter check enumerated all six adapters and the architecture test rejected an unregistered member in 0.095 s. Added a layer rule that also rejects external dependencies for this private formatter. Keep the final adapter check with the last caller migration so each intermediate revision can build. Compare against original functions compiled directly from the pre-change tree, including boundary values and deterministic samples.

### Byte display · C–D · Shared policy

- Compiled the original functions directly from `30a7ffa` alongside the new dependency-free, non-publishable crate. All 243,246 results matched across small integers, thresholds, multiples and deterministic 64-bit values. The shared policy tests cover the special handling of small engine values and the bridge rounding boundary. Existing binary KB labels remain a documented compatibility constraint.
- The guard moved from six findings to four, two, one and zero. The final CLI violation failed in 0.074 s and all checks passed in 0.066 s. The workspace now has 23 members. No registry or generated SDK change. Two shared policy tests, 107 core tests, 383 MCP tests, 23 bridge tests, three CLI tests, both strict Clippy targets, rustfmt and 597 script cases including two Darwin skips passed. A delayed pre-fix macOS job reproduced the Git pipe stall already addressed by [#232](https://github.com/schiste/Aetower/pull/232). Its 4,096-path case passed on this branch.

### Historical finding 20 · A · Repeated fixtures and release readers

- `rust/crates/aetower-mcp/src/lib.rs:3129,3335,3387,3439,3493,3566,5453` repeats the test data-source interface for seven cases. Medium. Use one test adapter and explicit fixture behavior. Retain the distinct error sources, probes, ordering, limits and timestamp filters. Keep production and trait contracts byte-identical.
- `scripts/verify-sparkle-distribution-matrix.sh:195–210`, `verify-published-release.sh:191` and `mirror-live-release-payload.sh:98–99` parse a cask with divergent shell expressions. Medium. Use one reader for the generated version and digest. Reject ambiguous metadata without executing remote input.
- `scripts/release-candidate.sh:38–46`, `release-public-preview.sh:94–103`, `publish-homebrew-tap.sh:30–35`, `generate-source-archive.sh:7–12`, `verify-public-preview.sh:104–109`, `verify-published-release.sh:7–12` and `package-macos.sh:28–38` independently source trusted local configuration. High. A relative filename can be checked in the current directory and then sourced from PATH. Source that exact file, retain optional, warning and required behavior and keep package override precedence.

### Fixture and release reuse · B–D

- Seven MCP sources share one test-only implementation. The 100,137 production bytes were unchanged. All 386 MCP tests passed with one manual case ignored. Strict Clippy, rustfmt and the clone check passed. The full Rust test-inclusive fingerprint count fell from 212 to 208. The production-only rate stayed below 2%.
- The release loader tests failed on two, then three, then the remaining two direct readers. Relative, absolute, missing, shadowed and space-containing names now resolve consistently while preserving export state, arguments and package precedence. The exact branch archive passed 601 script cases with two Darwin skips.
- The cask gate rejected all three old readers. The shared parser validates one version/build pair and one lowercase SHA-256 literal, with no evaluation of untrusted input. Six focused tests include the real generator with local stand-ins. Nineteen adjacent checks and warning-level ShellCheck passed. No publishing or external release traffic.

### Release cache · A · Reader invalidation

- `scripts/quality-package-smoke.sh:13–24,53–80` omits the new environment reader from the tracked input list. An edit between commits may restore a stale package. The bypass also misses explicit opt-in to loading notarization from the local file. Medium. Include the helper and force a rebuild for that opt-in. Test with inert smoke scripts and a fixture repository.

### Release cache · B–D · Input coverage

- The gate caught the missing helper and reproduced an identical key across an uncommitted edit. With the helper included, the same source produces a stable key and changing that file invalidates it. Explicit loading of local notarization settings skips the cache. Thirteen focused tests and ShellCheck passed. No signed package was created.

### Rust test discipline · A · Command-line client

- `rust/crates/aetower-cli/src/main.rs:33–118,125–388`, `client.rs:37–69`, `verbs.rs:46–433` expose fourteen verbs and human output paths, but only three table tests executed before this pass. High. The initial Linux coverage report recorded 101 of 790 instrumented lines (12.78%). Compare the live Clap command set with real parse cases, use local socket fixtures for dispatch, and render representative tool responses. Do not start the app, install a system command, sign or contact remote services.
- `install.rs:22–82` can unlink an unrelated executable on install and remove arbitrary links on uninstall. High. Separate review of symlink ownership and staging is needed before testing destructive paths.

### Command-line tests · B–D · Contracts and A · Defects exposed

- The gate failed in 0.002 s with missing parse and renderer cases. All fourteen command variants now have actual argument fixtures and the executable Clap graph is compared with the cases. Eleven renderer tests and nine socket cases cover ordering, limits, empty and missing fields, typed arguments, errors and exit codes. The client passed 27 tests before behavioral corrections. No live app or real install operation ran.
- `src/main.rs:127–134` advertises ten rows but requests the eight-row server default. Medium. Pass the requested count within the published 1–50 range from `aetower-mcp/src/tools/descriptors.rs:196` and retain the local display limit.
- `src/main.rs:295–320` turns diagnostics failure into a healthy exit. High. The planner approved retaining partial JSON with null diagnostics, showing unavailability in text and returning the existing tool failure status documented at `site/pages/cli.md:99–103`. Keep valid incident counts and persistence errors distinct.
- `src/install.rs:32–83`, `scripts/package-macos-pkg.sh:59–61` and `macos/Sources/AetowerUI/CommandLineToolInstaller.swift:69–103` can replace an unrelated path. High. The planner approved create-only installation, explicit conflict handling, a claim and identity check before removing a matching link, and recovery without overwriting a competing destination. The PKG runs as root and must never execute user-controlled helper code. Settings should delegate asynchronously to the unprivileged bundled tool.

### Command-line tests · B–D · Limits and partial diagnostics

- Both static checks failed against the old dispatcher in 0.006 s. The socket fixtures also saw an empty argument object instead of `top_entities: 10` and success when diagnostics failed. The new requests cover 10, 2, the lower bound of 1 and the upper bound of 50. Human output still honors a zero display limit.
- A failed second query reports the error on stderr and returns code 4. It preserves the host snapshot and a null diagnostics entry in JSON. Text output retains the host and reports unavailable diagnostics. Incident counts alone still return success. All 28 dispatch, renderer, argument and table tests passed along with strict Linux and Apple-target Rust checks.

### Installer ownership · B–D · CLI and package

- The CLI guard rejected the unguarded removal in 0.15 s and catches removal outside the private directory, unchecked replacement and missing identity checks. One direct dependency edge uses the existing locked rustix version. Linux tested 11 scenarios, including eight simultaneous installs, an inode swap, different target bytes, a racing restore and independent directory descriptors. The accepted direct absolute or relative link must still name this executable. A competing winner and the recovery copy are both retained when restoration would replace another file. No privileged fallback runs.
- The package guard caught forced replacement in 0.002 s. The root script now creates only a missing link by basename and never executes the helper. Seven tests with rewritten temporary paths passed, including dangling links, a symlink to a directory, a competing writer and repeated installation. ShellCheck with sourced files passed. The CLI page and its structured FAQ describe conditional installation. A successful package install does not guarantee that the command name was available.
- Both strict Rust targets and the dependency policy passed. Notices regenerated with 226 Rust registry packages and no unknown licenses. No system PATH entry, signed package or real account was changed. macOS filesystem behavior still needs native execution. Process termination during a claim can leave a private directory for manual recovery.

### Installer ownership · B–D · macOS Settings

- The initial check found seven violations in 0.138 s. Settings now uses the bundled, unprivileged CLI for both operations. Checks and the subprocess run off the main actor. One action at a time prevents double submissions, a 10 s deadline and 16 KiB stream limits bound capture, and late responses cannot overwrite a stopped session. A foreign or chained link offers a recheck, with no destructive recovery suggestion.
- Four portable Swift 6.2.1 cases used temporary files and an injected capture function. All passed, as did 43 related script checks, Swift parsing and the changed-file quality check. The integrated Linux runs passed 386 MCP and 344 other Rust tests, including 39 CLI tests. Eight manual tests were ignored. Script discovery ran 624 tests with two Darwin skips. The AppKit and SwiftUI target still requires macOS.

### Public disclosures · A · Network, administrator and installer behavior

- `PRIVACY.md:25–37`, `SECURITY.md:37–47` omit automatic Sparkle checks, configured browser and repository calls, VirusTotal and the separate administrator retry. High. See `scripts/package-macos.sh:255–262`, `UpdaterController.swift:17–31`, `aetower-reputation/src/lib.rs:184–194`, `repository_scorecard.rs:747–792`, both repository provider clients and `process_action.rs:620–644,731–789`. Distinguish the one-time MCP token, native confirmation, optional elevated execution and the separate Endpoint Security helper.
- `FleetService.swift:95–96,125–149` and `aetower-ffi/src/lib.rs:1467–1473` serve the current snapshot to a reachable TCP client without peer authentication, transport encryption or a file export filter. High. The receiver reading a few counters does not restrict the payload. This is opt-in and off by default (`SettingsStore.swift:591`). Explain the trusted network requirement, including when a saved setting restarts advertising. Leave the external protocol intact.
- `README.md:69–72` guarantees the package link even on conflicts. Medium. Explain create-only installation and safe resolution.
- `scripts/build-site-pages.py:146–157,518`, `site/index.html:1043,1156`, `site/pages/ai-agent-monitoring.html:69–71`, `site/pages/vs-activity-monitor.html:95–96`, `docs/download.md:59–60`, `docs/known-limitations.md:23–24` repeat incomplete outbound claims. High. Align the public text and structured FAQ with actual product behavior. Preserve all routes and delivery configuration.
- `FleetView.swift:88–138` and `SettingsView.swift:630–637` suggest only other Aetower installations can read snapshots. High. Give the same warning in the UI before the user chooses to enable Fleet and while reviewing settings.

### Public disclosures · B–D · Privacy and security

- The new source check identified all three missing disclosures in 0.002 s and detects a missing destination in a synthetic notice. The notice covers automatic update checks, provider API and OAuth requests, public and local Scorecard runs, hash and key transmission, configured endpoints, MCP tools and Fleet reachability. The security policy distinguishes MCP consent and the administrator retry. The README explains occupied paths.
- Ten disclosure, source and site generation cases passed. Review compared the wording with the actual listener, snapshot serializer, request builders, updater prerequisites, installer and retry. No transport, permission defaults, provider requests or release operations changed.

### Public disclosures · B–D · Website and onboarding

- The site gate caught each of the four existing pages or generator inputs in 0.008 s. The onboarding check caught both introductory documents in 0.011 s. The home page describes the shared snapshot, the FAQ mentions automatic update checks and the comparison pages distinguish local monitoring from external access. The initial setup documents link to the current privacy notice and explain CLI path conflicts.
- Twenty-two focused checks passed. Seventeen site cases included an isolated 35-page build. No page was deployed, URL changed or external service contacted in these checks.

### Public disclosures · B–D · macOS

- The in-app check caught both Fleet descriptions and the missing API key detail in 0.014 s. It passed together with seven related guards in 0.013 s. The setup and settings copy explain that clients require neither authentication nor the Aetower app. VirusTotal copy now mentions the key sent with a hash. All 632 script cases ran with two Darwin skips. Swift parsing, usage, reachability, target ownership and source duplication gates passed.
- The change is disclosure only. Fleet remains opt-in and its current transport still requires a trusted network. A peer authentication or encrypted transport rollout would need a separately approved protocol and compatibility design.

### Combined review · A · Storage presentation duplication

- The full diff against `23120fc` passes blocking quality checks but reports 86 design warnings. In `StorageDiskMap.swift:13–341` 24 warnings cover label styles, duplicate map tile shapes and borders. In `StorageExplorerViews.swift:95–332` 15 cover the loading overlay, label styles, sort icon and warning row. In `StorageView.swift:6847–7044` 47 concern row styling, including four nearly identical status badges at 6947–6978. Medium, high confidence. Reuse typed typography and spacing, share the map fill and stroke primitives and group status badge styling.
- Preserve hierarchical label styles, original point sizes and spacing, per-tile gradient and stroke opacity, canvas order, hit areas, the four independent badge predicates, callbacks and view ownership. No changes to paging, selected IDs, classification, cleanup or network access. Use the existing quality guard patterns as the scoped regression check, including the row blocks when their batch starts.

### Combined review · B–D · Disk map and Explorer

- Running existing quality rules against both extracted children reproduced the 24 and 15 warnings in 0.005 s. Synthetic literals failed as expected. Shared symbols, typography, clip and row shapes and tile fill and border definitions now cover both children. The canvas remains between the gradient and its border. The same page loading state drives the centered progress view.
- Ten focused checks passed along with Swift parsing, usage, reachability and 634 script cases with two Darwin skips. The scoped quality check reported no issues. Native rendering still requires macOS.

### Combined review · B–D · Artifact and table rows

- The gate reproduced both row warnings and four duplicate badge definitions in 0.008 s. The four flags remain independently visible under the same conditions. The compact and full row sizes, secondary and tertiary text hierarchy, warning and error tones and neutral partial-size fill were retained.
- Twelve focused checks passed. The full script suite ran 636 tests with two Darwin skips. Swift 6.2.1 typechecked the component, four call patterns, map and Explorer against isolated stand-ins with strict concurrency and warnings as errors. A negative control verified that the simulated sendable Canvas rejects isolated UI state. SDK overload resolution, colors and native rendering still require macOS.

### Combined review · A · Source coverage and caveats

- The repeated full-baseline diff after the row change now groups three moved lines in `StorageView.swift:7062,7070–7071` with the extracted rows. Low. Use the same caption and hierarchical secondary label styles in those two disclosure sections, leaving expansion, content and ordering unchanged.

### Combined review · B–D · Source coverage and caveats

- The expanded check caught both sections in 0.008 s. After replacing the three literals with the corresponding typed styles, twelve focused tests, Swift parsing, usage, reachability and the working-tree quality check passed. Only typography and text hierarchy references changed in the view.

## Integrated assessment · 6a8e98d

The [status report](AUDIT_STATUS.md) revisits all nine categories from the historical review. The initial [discovery PR](https://github.com/schiste/Aetower/pull/69) contained only the requested ledger. The implementation series used 3–5 files per change. The superseded [#163](https://github.com/schiste/Aetower/pull/163) was closed. [#164](https://github.com/schiste/Aetower/pull/164) corrected the regression before [#165](https://github.com/schiste/Aetower/pull/165) replaced that change. The ordered checklist above maps topics to PR ranges.

- Follow-up work after the four waves covers safety, execution consent, release preparation, attribution, CI and documentation in [#225](https://github.com/schiste/Aetower/pull/225) through [#254](https://github.com/schiste/Aetower/pull/254). Storage, lifecycle, persistence, formatting and release fixtures continued through [#277](https://github.com/schiste/Aetower/pull/277). The CLI and installer work spans [#278](https://github.com/schiste/Aetower/pull/278) through [#282](https://github.com/schiste/Aetower/pull/282). Public disclosures and the combined design review finish in [#283](https://github.com/schiste/Aetower/pull/283) through [#289](https://github.com/schiste/Aetower/pull/289).
- Full diff from `23120fc` passed the pre-push quality guard with zero issues and `git diff --check`. The two-language baseline comparison went from 265 to 208 Rust fingerprints and 57 to 46 Swift UI fingerprints. No new fingerprints were admitted. Production checks measured 1.35% and 0.87% respectively. The separate Rust comparison including test code remains above 2% at 2.46%.
- Linux tests passed 730 Rust cases across the isolated MCP and other workspace runs. Instrumented binaries passed 729 cases, excluding doctests and skipping the manual live-database harness. Measured line coverage changed from 76.50% to 77.81% across the workspace and from 12.78% to 92.51% in the CLI, including inline tests. The final source archive passed 634 script cases with two additional Darwin-only skips. Its native SwiftUI build and signed release are unverified here.
- The script and static gate results are scoped. Timings are local measurements for particular checks and controls. The full suite, compilers, coverage, dependency refresh and multi-language clone comparisons take longer than two seconds. Hosted macOS builds were queued when the assessment was written.

- Gitleaks 8.30.1 reported no leaks across the audited commits. SwiftLint 0.65.1 passed in strict mode over the configured targets. Semgrep 1.190.0 passed the local rules with metrics off. ShellCheck 0.11.0 passed all scripts and both hooks at the CI warning threshold. The Linux lint runs used isolated tools outside the checkout. The macOS application build, release and hardware checks remain separate.

## Native build follow-up · History diff

### A · Cloud compiler finding

- [Delayed macOS job](https://github.com/schiste/Aetower/actions/runs/52445770869/job/162239513185) at `AppState.swift:5601`, still present on merged `843caba` at `macos/Sources/AetowerUI/AppState.swift:5665–5683`. High, reproduced by inspection. A trailing bare cancellation return inside `worker.read` makes the history comparison closure infer Void and discards `EngineBridge.swift:188–200`'s JsonQueryResult. The original source gate only checked executor placement. Require the bridge result type and reject discarded values inside read closures. Keep the queue's preflight cancellation, caller cancellation and selected-snapshot checks. Other delayed diagnostics at CredentialDraftTests.swift:8 predate the correction in #221.

### B–D · Keep the typed history result

- The expanded bridge guard found the dropped result at line 5665 in 0.013 s. Swift 6.2.1 independently reproduced the same Void conversion error by compiling the exact method with the actual queue and generated result type against a fixture bridge. Explicitly type the worker closure, return the value and leave post-read cancellation in the caller.
- The same method compiled with strict concurrency and warnings as errors, then passed normalized ranges, superseded selection, cancellation and equal timestamps. The two queue tests and four static checks passed. The full script suite ran 638 tests, including two Darwin-only skips. Strict SwiftLint and Semgrep passed. Review confirmed the stale-selection and cancellation guards still precede publication.
- Separate manual checks on the unchanged Rust sources exercised the seven release benchmarks, the ignored export of 49 tool definitions and two indexed and overview reads in an isolated synthetic database. All returned successful results. The four history fixture shapes and UI trend outputs matched across retained implementations. These runs do not establish native UI performance or real database timings.

## Native build follow-up · CLI probe sockets

### A · Cloud test finding

- [Delayed test log](https://github.com/schiste/Aetower/actions/runs/52468049387/job/162312742231) showed nine CLI scenarios failing with Darwin EINVAL at `rust/crates/aetower-cli/src/tests/dispatch.rs:99`. High confidence. The fixture arms SO_RCVTIMEO on the already-disconnected reachability probe before checking for EOF. Production already checks for a closed peer in `aetower-mcp/src/transport.rs:866–887`. Keep that code and the external framing unchanged.
- Have the test server distinguish EOF from a real frame before setting timeouts. Bound the wait for the first byte by the dispatch deadline, preserve buffered data and report errors from live connections. Exercise disconnected, idle and framed peers with local socket pairs.

### B–D · Distinguish probe EOF from the first request

- The gate failed on line 99 in 0.009 s and now passes four cases in 0.007 s. The fixture checks for buffered data using a nonblocking reader and bounded retries. EOF ends a probe, a silent live connection times out and a real request keeps every byte before arming read and write timeouts. Other errors still fail the test.
- All 41 CLI tests passed. Twenty repetitions with eight test threads passed 240 dispatch cases and left zero socket directories. The integrated workspace passed 346 non-MCP and 386 MCP tests. Both strict Rust targets, rustfmt, Semgrep, reachability, layering and source duplication checks passed. Script discovery ran 639 cases with two Darwin skips. The production server already verifies closure with a nonblocking peek and required no change. Native confirmation of the test fix is pending.

## Integrated review · CI workload

### A · Queue and range inspection

- `.github/workflows/quality.yml:3–10,18–33` ran a native suite per pull request and again for pushes to master. The per-ref concurrency group did not bound independent PRs. High confidence, 124 unfinished Mac checks. GitHub accepted 123 cancellations. The last job was already canceled with zero steps. Canceled 79 stale Linux runs from merged or closed audit branches too. A fresh repository-wide inventory returned zero running, pending, requested, waiting or queued checks.
- `.github/workflows/clones.yml:2–20` already allocates one Ubuntu job per PR. Bundle fast source, architecture and policy tests there, cancel superseded heads and keep the expensive Mac suite for release tags and one manually selected integration revision. Keep coverage independent.
- `scripts/ci-local.sh:343–391,570–573,632` and `scripts/quality-guard.py:169–175` can select HEAD or only the last merge on a hosted master checkout. High confidence. Validate the integration base as a strict ancestor and pass the full range to both scanners. Preserve local hook behavior and all blocking dependency checks. Nine existing policy and duplication cases passed before edits.

### B–D · Integrated native verification

- The trigger guard rejected the old workflow in 0.104 s. The new guard and a three-commit Git fixture passed in 0.324 s. Negative controls cover PR and branch triggers, missing or malformed bases, the head itself and an unknown commit. Manual dispatch and both tag paths pass the selected base into the guard and pre-push input.
- One Ubuntu job now checks PR source changes and supersedes earlier heads of the same PR. The full Mac gate runs only for tags and deliberate integration dispatches. Manual runs share a concurrency group, preserving the active build. Verification of a merged revision requires that dispatch.
- Actionlint 1.7.12 including ShellCheck passed. Thirteen fast test cases, reachability, layer checks, the working tree guard, whitespace and 641 script cases including two Darwin skips passed locally. Reviewed event inputs, quoting, access scope, blocking checks and the absence of changes to local hooks.

## Integrated review · Git fixture and inventory isolation

### A · Inherited repository settings

- `rust/crates/aetower-mcp/src/reports/storage/repo.rs:1062–1066,1994–2002` and `tests/mod.rs:9453–9462,9542–9559` inherited Git hook environment settings for both inventory reads and fixture changes. High confidence. An inherited GIT_INDEX_FILE can redirect a fixture's add and GIT_DIR can override the selected repository. Clear Git's repository-local environment in the common builder. Isolate fixture configuration, templates and hooks. Keep ordinary user ignore rules for production reads.
- The three lifecycle cases passed with local sockets enabled. Sandbox-only runs denied socket writes with EPERM in the command tests. Verify the change with a disposable external index and a real 4,096-file pipe test outside that restriction.

### B–D · Keep Git work inside the selected directory

- The gate failed in 0.137 s on inherited GIT_DIR. An actual run with GIT_INDEX_FILE pointed to an absent scratch file created that outside index even though all three original tests passed. Repeating it on the patch left the file absent. All eight lifecycle and overlap cases passed.
- Clear the repository-local variables listed by Git. Both fixture builders now disable global and system configuration, hooks and templates. Set the test branch on init so failure is observed. No global process environment changes or user Git configuration edits.
- All 386 automatic MCP cases passed in isolated storage with one manual harness ignored. Linux and Apple target strict Clippy, rustfmt, working-tree review and reachability passed. The review found no change to user-facing paths, installed configuration or Git output parsing.

## Integrated review · Installer and staging destinations

### A · Paths that can be redirected

- `scripts/package-macos-pkg.sh:59–63` checks the CLI directory for symlinks before creating it, then resolves the destination a second time for the privileged link. A concurrent rename can redirect that link. Pin the verified physical working directory and retain create-only behavior. No tests may touch the real PATH.
- `scripts/prepare-release-payload.sh:88–109` rejects literal and resolved input/output overlaps before either mirror mode. Case and Unicode aliases on common macOS volumes can defeat the check before destructive staging. Compare both forms under canonical normalization and case folding. Fail closed even on case-sensitive test volumes. Existing packaging, smoke-cache and reuse suites passed 21 cases.

### B–D · Pin the parent and compare aliases

- The swap fixture redirected a link in 0.169 s. All three alias probes reproduced unsafe staging in 0.383 s. Postinstall now changes into the physical directory, verifies it and links relative to the pinned directory. The existing destination is still protected by create-only linking. Both lexical and resolved paths are normalized before the staging overlap check.
- All 31 focused packaging, notice and reuse tests passed. ShellCheck and working-tree checks passed. Reviewed for unintended path expansion, symlink traversal after the directory change, error propagation and compatibility with the best-effort CLI install. No real installer, release directory or deployment was used.

## Integrated review · Package validation

### A · Partial inputs and uncertain artifacts

- `scripts/generate-third-party-notices.sh:63,75–152` embeds a package count in a heredoc and pipes queries into sort. A failed query can still publish partial output. High confidence. Capture and check every producer before publishing the temporary notice.
- `scripts/quality-package-smoke.sh:15–80,131` omits custom icon bytes, Git tag and history depth, and loses earlier failures in pipelines. The same HEAD can yield different version and build metadata. Check all hash producers, bypass cache when a release file can inject further inputs or hashing is incomplete and test a change in place. Preserve signing and notarization opt-ins.

### B–D · Check each package input

- Five negative controls failed as expected in 0.745 s. A query that wrote one line and failed still replaced the last notice. Custom icon changes, a new tag, dynamic release settings and missing tracked input all permitted cache reuse or storage before the fix.
- Query and sort separately before moving the notice. Include the commit count, tag and external icon digest, bypass reuse for executable release settings and non-root invocations, and rebuild without caching if file enumeration or hashing fails. Checked for unintended changes to release defaults and failure statuses.
- All 37 targeted cases, ShellCheck and working-tree checks passed. Offline regeneration matched the prior notice byte for byte (462,611 bytes, 226 registry packages, one Swift package and no unknown Rust licenses). No signing, network publishing or installer execution.

## Integrated review · Storage Explorer retry

### A · Wrong page after a failed navigation

- `macos/Sources/AetowerUI/StorageExplorerViews.swift:115–121` reconstructs Retry from the last displayed offset and the default page limit. `StorageItemsPager.swift:94–105` intentionally keeps the previous page after a failure. High confidence. An unsuccessful navigation from offset 0 to 100 retries 0. Use the failed request with its original report stamp, roots, offset, limit and ordering. Drop stale requests if the report changed. Seven portable pager checks passed before the change.

### B–D · Retry the original request

- The button guard caught offset reconstruction in 0.150 s. Retry now uses the current report's failed request. A second click while loading is ignored. The pager still owns cancellation and coalescing.
- All seven Swift fixture cases passed, including an AppState projection with the corrected method. The fixture retained offset 22 on failure and retried offset 100, limit 20 with a different sort, clearing the error only after the new page returned. Ten fast cases, Swift parsing, usage, reachability and diff checks passed. The fixture uses a stand-in bridge and does not render SwiftUI.

## Integrated review · Browser probe identity

### A · Draft changes can invalidate the wrong probe

- `macos/Sources/AetowerUI/SettingsView.swift:140–153,2168–2201,2618` populates a saved endpoint on appearance and immediately tests it. A later change notification can cancel the matching new probe. Medium confidence for the SwiftUI event order. A failure from an edited endpoint can also remain visible because the observer only resets busy states. Key both active and completed feedback by endpoint and shared revision. Retain cancellation on disappearance, disable, reset and supersession.

### B–D · Compare the notification to the active input

- The gate failed in 0.341 s on the old observer and unscoped feedback. Capture the endpoint and revision together. Only retire feedback for a different input, recheck after suspension and update the identity after a successful launch saves its endpoint. Cancellation still clears the task, captured input and status.
- Three portable Swift cases passed. A harness using the actual observer and probe method preserved a matching startup task, removed a stale failure after editing and canceled a task after a revision change. Ten script cases, parser, reachability and diff checks passed. This exercises the event order explicitly using a stand-in for the view, without starting Chrome.

## Integrated review · Shared window visibility

### A · Closing one view interrupts another

- `macos/Sources/AetowerUI/HistoryView.swift:171–185` and `DiagnosticsView.swift:125–134` pair appearance with disappearance by setting a shared boolean. `AppState.swift:812–814,1674–1691` cancels history work and updates lag monitoring for every close. High confidence. Two open windows can still have a visible consumer after the first closes. Track active view identifiers, perform work on first arrival and last departure and retain both published setters. Keep independent telemetry demand and the existing shared history range semantics.

### B–D · Retain work while a window is visible

- Both panels failed the ownership guard in 0.191 s. Each appearance now registers a stable view identifier and each disappearance removes only that identifier. Independent history and diagnostics sets notify AppState on the first arrival and last departure. Existing public setters retain separate ownership from SwiftUI. The history filter itself remains shared.
- Three window lifetime tests and a Swift fixture using the actual visibility methods passed. The fixture covered two owners, duplicate arrivals, unmatched closures, reopening and interleaving with the public setters. Eleven targeted static cases, parser, reachability and strict SwiftLint passed. Reviewed for state changes between registering and canceling a view, including canceled tasks.
- Integrated local checks passed 386 MCP and 346 other Rust cases, 647 script cases including two Darwin-only skips, strict Apple-target and Linux Clippy, dependency policy, Semgrep, ShellCheck and production duplication limits (1.35% Rust and 0.87% Swift). The final native result must come from the single integration run. None of the follow-up PRs requests a Mac runner.

## Rust test isolation · Storage SQLite ownership

### A · Discovery on 2949fdc

- `rust/crates/aetower-mcp/src/reports/storage/state_store.rs:45–74` uses a process-wide fallback SQLite path outside explicit fixtures. Eight-thread baseline passed all 386 automatic cases, but left a 4,116,480-byte shared database on disk. A successful run cannot rule out interference. Use distinct test-thread ownership with cleanup after the last user.
- `storage/tests/mod.rs:5–16,60–76` serializes even independent databases and deletes predictable directories before claiming them. Use atomic private directory creation and scoped, nestable ownership. Preserve repeated fresh fixtures inside the same test.
- `storage/jobs.rs:799–805` and `storage/jobs/concurrency_tests.rs:6–18` launch workers and ten callers that must share the initiating test's database. Carry the owner explicitly across those threads. Keep production paths, SQLite settings, the real concurrent writes and the hosted test runner unchanged until verified.

### B–D · Independent SQLite lifetimes

- The isolated Rust gate failed on the process-wide fallback in 0.446 s. Two native tests then passed in 0.460 s including compilation. Independent threads get separate private directories. Explicit nested scopes restore prior ownership. Workers and concurrent callers hold the originating reference until completion.
- Atomic directory creation skips existing entries without deleting them. Last-owner cleanup reported no errors. Both fresh eight-thread and serial runs passed 388 automatic MCP tests with one manual harness ignored and zero residual test-index directories, compared with one shared database before. The test-specific global mutex is gone. Production database and scan behavior is unchanged.
- Both strict Rust targets, rustfmt, reachability, quality guard, 647 script cases including two Darwin skips and both duplication checks passed. Reviewed worker lifetime, early returns, unwind and sharing of real SQLite writes. The shared report cache and other process-level test state remain reasons to retain serial CI until wider stress testing.

## Fleet · Complete, bounded request and response handling

### A · Discovery and contract

- `macos/Sources/AetowerUI/FleetService.swift:126–153` exported the current host and process snapshot after any non-nil TCP read, before checking the request. High confidence. Validate the existing GET / message before serialization, limit concurrent receive slots and retain the existing 15-second deadline. Do not send a snapshot to malformed requests.
- `FleetService.swift:249–280,350–355` treated a single network callback as the full response, ignoring HTTP status and length. High confidence. TCP can split headers or JSON. Require a complete 200 response with a valid byte count, or EOF for a close-delimited response. Keep the existing 1 MiB receive ceiling, bounded headers, connection identity checks and exact outbound bytes. No TLS or authentication claim. The baseline passed nine Swift fixture tests with Network stand-ins.

### B–D · Require the complete message

- The gate failed on unconditional export in 0.111 s. The listener now rejects incomplete or malformed requests before snapshot creation, limits headers to 8 KiB and allows up to 32 simultaneous incoming connections. The poller accumulates fragments up to the existing 1 MiB maximum. Close-delimited replies wait for EOF. Status, duplicate lengths, truncation and unsupported transfer coding are checked before decoding. Old callbacks still verify connection identity.
- Thirteen Swift fixture tests passed with the real service logic and Network stand-ins. Coverage included every byte split, multibyte JSON, invalid replies, an invalid request returning no snapshot, exact response bytes, concurrent admission and cancellation. Thirteen Fleet source checks, 648 script cases including two Darwin skips, strict SwiftLint, target checks, reachability and duplication gates passed.
- Reviewed the retained timeouts, weak captures, terminal receive paths and valid GET and JSON wire bytes. A well-formed request still requires no credentials. Keep Fleet disabled on untrusted networks.

### Native verification follow-up — runner capacity

- .github/workflows/quality.yml:27 pinned the single integration job to Apple Silicon. Runs 52531067700 and 52616862065 both ended before step one. GitHub reported hosted runner capacity constraints.
- Keep tags and normal dispatch on macos-15. Allow only an explicit manual switch to one standard Intel runner. No matrix or automatic retry.

- The gate failed on the previous workflow and rejects an unlisted runner. Eight dependency policy tests and actionlint passed. Reviewed dispatch defaults, tag behavior, compiler cache architecture keys and unchanged permissions.

### #11 Fleet v2 — approved breaking migration, transport

- FleetService.swift:24,95,253 exposed a legacy plaintext listener and dialed arbitrary Bonjour endpoints. Require a dedicated Keychain credential before advertising, separate v2 discovery and enforce TLS 1.2 PSK AES-GCM on both paths. No legacy fallback.
- FleetService.swift:166,259 exported and requested data without negotiated membership checks. Verify metadata before application traffic. Close every view's live sessions synchronously on credential replacement. Shared keys confer group access, not device identity.

- The gate rejected the previous transport. A cycle test caught a credential-to-service dependency, now removed. 649 Python cases ran (two platform skips), strict SwiftLint and 13 stubbed Swift lifecycle cases passed. Reviewed stale callbacks, weak owners, bounded framing and key replacement. Real TLS loopback tests are pending macOS.

### #11 Fleet v2 — pairing and consent

- FleetView.swift:19,89,144 and SettingsView.swift:643 lacked pairing, still described plaintext sharing and displayed unverified peers. Gate pairing before enabling. Let the user generate or import a group code while stopped. Clear transient material on dismissal or timeout. Remove stale pairing state across windows and surface failures.

- Updated the disclosure gate first and saw three failures on the old UI. Script checks, Swift parser, strict lint and 14 isolated Swift tests passed, including injected Keychain failures. Reviewed hide, retry, forget and cross-window stop behavior. Native SwiftUI interaction remains a Mac check.

### #11 Fleet v2 — privacy, security and migration

- PRIVACY.md:33, SECURITY.md:38 and AUDIT_STATUS.md:24 described open access or a pending protocol decision. Document the approved break, shared authority, local removal and all-device rotation. Keep the legacy warning for older builds.

- Two disclosure checks failed before editing. All eight passed after review against the service name, negotiated cipher, Keychain behavior, view lifetime and control labels.

### #11 Fleet v2 — public guidance

- docs/download.md:62, docs/known-limitations.md:24, scripts/build-site-pages.py:155 and site/index.html:1150 described every reachable client as eligible. Distinguish older releases from paired v2. Retain the trusted-network warning and verify the site build.

- The four-page text probe failed on the old homepage and now passes. All 647 applicable script tests passed, including the isolated 35-page build. Two Darwin-only checks await macOS. Reviewed version boundaries and links. No site deployment.

### #13 and #10 — avoid source builds on the Intel fallback

- .github/workflows/quality.yml:131,169 spent nearly 11 minutes building cargo-deny and over 30 minutes installing the remaining tools on run 52621202683. Current SwiftLint, ShellCheck and Semgrep formulas have no Intel bottle. Keep the ARM path unchanged. Verify Intel archives against published digests before extraction and require pinned binary wheels for Semgrep.

- Verified all four archive hashes, layouts and Intel executable slices. Downloaded all 66 pinned Intel wheels with hash checking. The new gate failed on the old install and passed after the change. 650 script cases (two platform skips), actionlint and ShellCheck passed. Reviewed cache separation and mandatory preflight. Native execution pending.

### #11 — native Fleet handshake verification

- Run 52628511043 passed 12 stages. FleetKeyTests.swift:69–85 observed no server result for all three clients. Seven assertion failures came from that single test, including repeated unwrap errors. A port property alone does not establish listener readiness.
- Require explicit readiness on loopback with an assigned port. Capture client and server failures separately and use wall-clock deadlines. Exercise the exact test and production transport in a small standalone Swift package before the expensive build. Retain all assertions in the full suite.

- Verified the extracted SwiftPM target graph and parser, actionlint, the temporary red gate and all 649 applicable Python cases. Two Darwin checks remain native. Reviewed loopback-only binding, bounded deadlines and unchanged production authentication checks.

### #8 — monitor cancellation and publication

- On run 52635390522 Fleet TLS passed both standalone and integrated. ProcessResponsivenessTests.swift:221 saw three calls instead of two. The second scan could publish the new value while a redundant third worker was queued. Ten yields did not establish publication.
- ProcessResponsiveness.swift:174–181 retains one worker slot and checks generation at publish. Keep that contract. Check cancellation before starting native work, reject late results as before and expose read-only slot occupancy internally. Test the queued, started and published states independently.

- The queued-work regression test failed with the old scan call and passed after the guard. Nine portable Swift tests passed in 20 consecutive runs. All 650 applicable Python tests and strict lint passed. Reviewed ownership of the detached slot and cancellation during a native call. No API changes.

### Phase D — integrated macOS result

- [Run 52639097096](https://github.com/schiste/Aetower/actions/runs/52639097096) on master 9cef7bcd0e1179811b71682345fa4e47e1f453c6 passed all 16 executed stages on macOS 15 Intel. Swift test built every product, so the redundant build step was skipped. No PR triggered a full native job.
- 652 script tests, 766 Rust test passes (nine manual cases ignored), 419 XCTest cases and 16 Swift Testing cases. Both Fleet handshakes and the multiwindow regression passed. Benchmark budget, telemetry and package smoke passed.
- The initial ARM allocation failed before checkout. Stopped the Intel Homebrew source build. Subsequent integrated runs exposed the handshake fixture timeout and monitor race. Reviewed the fixes and recorded this green source revision without triggering another paid build for documentation.
- AUDIT_STATUS.md:33–37 and docs/local-ci.md:87 needed refreshed native evidence and storage fixture ownership. Remaining release, ARM hardware, cross-device, coverage, contract and provenance limits are explicit. No release or deployment.

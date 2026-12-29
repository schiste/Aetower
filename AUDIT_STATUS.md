# Aetower audit assessment

The [ledger](AUDIT_LEDGER.md) records all 15 scoped audits, in order, from
[the discovery baseline](https://github.com/schiste/Aetower/commit/23120fc06eab929e57396b91fd16c998dca3b418)
through [the reviewed source tree](https://github.com/schiste/Aetower/commit/6a8e98d2dac7e3353e88dc0b2bb3284622e63d0b).
The ledger also tracks later native build and test corrections.
The [September scorecard](AUDIT-2026-09-29.md) describes an older revision.
Its nine categories have no defined A+ threshold. The evidence below leaves
several open questions, so a blanket A+ is unverified.

## What changed for users

- An interrupted history clear or prune rolls back instead of leaving partially
  deleted records. Older storage databases migrate before new indexes are built.
- Ten simultaneous storage starts share one job. Dirty-path scoring used five
  SQL statements for 8,192 candidates in both cold and warm fixtures, down
  from 16,388. A later event remains pending when a worker finishes older work.
- Process actions require native confirmation and target identity checks.
  Switching credentials invalidates provider state across windows.
- The CLI requests the advertised top count. A failed diagnostics query now
  returns status 4 while preserving the host snapshot in JSON. Installation
  preserves conflicting files and links.
- [Privacy](PRIVACY.md) describes automatic update checks and the data sent
  by integrations. **Keep Fleet off on untrusted networks.** Fleet v2
  shares host and process snapshots over TLS with pairing code holders.
  Disable plaintext Fleet on older releases and [upgrade all members](SECURITY.md#fleet-pairing).

## Evidence by original category

| Category | Verified in this pass | Remaining limits |
|---|---|---|
| Rust quality | Formatting and strict Clippy passed for 23 crates on Linux and for the Apple arm64 Rust target, including undocumented unsafe blocks. Dependency policy passed after replacing four yanked versions. | Cross-checking Rust with external link declarations does not test the Apple SDK, linking, hardware or FFI execution. Five duplicate-version warnings remain in the dependency graph. |
| Security | Issued approvals, stale targets, rollback, access revocation and concurrent link replacement have regression cases. | Live administrator prompts and APFS behavior require a Mac. The OS can change a process between the final check and command dispatch. Fleet v2 authenticates a group. Native handshakes and live multi-Mac rotation still require verification. |
| Rust tests | 388 MCP tests and 346 other workspace tests passed, including 41 CLI cases. Eight manual cases were ignored in those runs and passed separately with synthetic data. Linux LLVM coverage reached 51,498 of 66,183 lines (77.81%). The CLI reached 828 of 895 (92.51%), up from 12.78%. | Test binaries run serially with isolated state. Coverage includes inline tests, excludes dedicated test files and omits unavailable platform paths. The separate instrumented run excludes doctests and skips the live database timing harness. |
| Swift tests | The full gate invokes Swift tests. Portable Swift 6 fixtures covered authentication, observation, paging, cancellation and ownership. An extracted method reproduced a native history diff compile failure. The typed correction passed Swift 6 strict concurrency with a fixture bridge. Some checks use SDK stand-ins. | Native SwiftUI, AppKit, Keychain and rendering are unverified on this Linux host. The final macOS workflow had not completed at the time of review. No app-wide Swift coverage figure is available. |
| Architecture | Layer, cycle, reachability and duplication checks passed. Shared policies cover storage, byte formatting and process consent. Runtime duplication measured 1.35% for Rust and 0.87% for Swift at 60 tokens. | Large files remain, including StorageView.swift (10,557 lines), AppState.swift (6,815) and state_store.rs (7,062). The separate Rust comparison including tests still measures 2.46%, down from 3.74%. |
| CI/CD | The Fleet transport checks brought the suite to 649 script cases with two Darwin skips. The full diff passed the quality guard. Gitleaks, strict SwiftLint, ShellCheck and the local Semgrep rules passed. | Coverage runs on tags or manual dispatch. The macOS queue delayed results. A merge alone is insufficient evidence of a passing native run. Check [master quality runs](https://github.com/schiste/Aetower/actions/workflows/quality.yml?query=branch%3Amaster). |
| Documentation | MCP documentation derives from the tool inventory. The isolated site build rendered 35 pages. Eighteen public claim checks passed. | Two claim checks require local release artifacts. The [deep scan defaults](docs/local-mcp.md) still differ between the published descriptor (8 and 120) and omitted arguments in the handler (5 and 80). Changing either affects callers. |
| Release engineering | Fixtures verified staged artifact reuse, input-sensitive caching, notices before signing, checksums and installer conflicts. | No signed release, notarization, Gatekeeper check, live update from a previous build or deployment was performed. [Release requirements](SECURITY.md) still apply. |
| AGPL compliance | Source mapping and generated notices cover first-party code and inventory 226 Rust registry packages plus Sparkle. The offline generator reported zero unknown registry licenses. | [Attribution scope](OPEN_SOURCE.md) lists generated files and unresolved Aethyme provenance. SDK-derived material and distribution obligations need review. The inventory is engineering evidence only. |

## Reproducing the checks

See [local CI](docs/local-ci.md) for tool prerequisites and the native gate.
Run the following from the repository root with the pinned tools available.

```sh
python3 -B -m unittest discover -s scripts/tests
python3 -B scripts/quality-guard.py --mode pre-push --diff-base 23120fc
python3 -B scripts/check-source-duplication.py
bash scripts/check-clones.sh 23120fc
python3 -B scripts/validate-public-claims.py
sh scripts/test-rust-workspace.sh
python3 -B scripts/measure-rust-coverage.py
```

The two Git comparisons need the discovery commit in local history. The
instrumented runner requires the matching LLVM tools. Use disposable storage
outside a Git worktree for fixtures that classify project paths. The two
duplicate-code checks use different scopes. The production budget covers the
application sources. The baseline comparison also guards test code against
new duplicate fragments.

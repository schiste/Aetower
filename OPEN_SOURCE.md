# First-party source attribution

[REUSE.toml](REUSE.toml) maps first-party source paths to the copyright
notice in the [README](README.md) and the `AGPL-3.0-only` identifier in
the [Rust workspace](rust/Cargo.toml). See [LICENSE.md](LICENSE.md)
for the terms. The mapping covers application code, tests, build and release
scripts, Git hooks, the release router and website HTML.

The mapping excludes documentation, license texts, data, artwork, generated
output and third-party material. Two groups of source files need separate review.

- [The Swift binding generator](scripts/prepare-swift-bindings.py) produces
  `macos/Sources/AetowerBindings/aetower_ffi.swift`,
  `macos/Sources/aetower_ffiFFI/aetower_ffiFFI.h` and
  `macos/Sources/aetower_ffiFFI/module.modulemap`.
- Attribution for `.codex/skills/aethyme/aethyme-explore`, the Aethyme
  skill wrapper, remains unresolved. Check its upstream terms before assigning
  a license.

Run `python3 -B -m unittest scripts.tests.test_license_coverage` in a Git
checkout to check the mapping. When adding a source language or directory,
review its provenance and update the [coverage test](scripts/tests/test_license_coverage.py)
and path patterns as needed. Keep generated and external code outside the
annotated paths. The check covers source attribution only. It does not assess
dependency licensing or legal compliance.

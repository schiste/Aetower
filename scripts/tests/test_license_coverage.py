"""Verify first-party source attribution without requiring the REUSE CLI."""
from pathlib import Path
import re
import subprocess
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[2]
LICENSE = "AGPL-3.0-only"
COPYRIGHT = "Copyright (C) 2026 Aetower contributors."
ATTRIBUTION = {
    "SPDX-License-Identifier": LICENSE,
    "SPDX-FileCopyrightText": COPYRIGHT,
    "precedence": "aggregate",
}
SOURCE_TYPES = {
    ".c", ".cpp", ".css", ".h", ".html", ".js", ".m", ".mjs", ".mm",
    ".modulemap", ".py", ".rs", ".sh", ".swift", ".ts",
}
EXCLUDED = {
    # Generated together by scripts/prepare-swift-bindings.py.
    "macos/Sources/AetowerBindings/aetower_ffi.swift",
    "macos/Sources/aetower_ffiFFI/aetower_ffiFFI.h",
    "macos/Sources/aetower_ffiFFI/module.modulemap",
    # External Aethyme skill wrapper. Its attribution is unresolved.
    ".codex/skills/aethyme/aethyme-explore",
}


def first_party_source(name):
    path = Path(name)
    if name in EXCLUDED or {"generated", "vendor", "third-party"}.intersection(path.parts):
        return False
    return path.suffix.lower() in SOURCE_TYPES or name.startswith(".githooks/")


def coverage_issues(names, annotations):
    # Restrict the manifest to literal paths and single-component REUSE globs.
    patterns = []
    for entry in annotations:
        if any(entry.get(key) != value for key, value in ATTRIBUTION.items()):
            yield "unexpected attribution or precedence"
        for glob in entry["path"]:
            if "**" in glob or not re.fullmatch(r"[a-zA-Z0-9._*/-]+", glob):
                raise ValueError(f"unsupported REUSE pattern: {glob}")
            patterns.append(re.compile(re.escape(glob).replace(r"\*", "[^/]*")))

    for name in names:
        matches = sum(p.fullmatch(name) is not None for p in patterns)
        if first_party_source(name):
            if matches != 1:
                yield f"{name}: expected one first-party match, found {matches}"
        elif matches:
            yield f"{name}: outside first-party source scope"


class LicenseCoverageTests(unittest.TestCase):
    def test_repository(self):
        readme = (ROOT / "README.md").read_text()
        self.assertIn(f"(`{LICENSE}`)", readme)
        self.assertIn(COPYRIGHT, readme.splitlines())
        workspace = tomllib.loads((ROOT / "rust/Cargo.toml").read_text())["workspace"]
        self.assertEqual(LICENSE, workspace["package"]["license"])
        paths = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached"],
            cwd=ROOT, text=True, timeout=5,
        ).split("\0")
        self.assertIn("scripts/tests/test_license_coverage.py", paths)
        manifest = ROOT / "REUSE.toml"
        data = tomllib.loads(manifest.read_text()) if manifest.exists() else {}
        issues = list(coverage_issues(paths, data.get("annotations", [])))
        self.assertEqual(len(issues), 0, "\n".join(issues[:10]))
        self.assertEqual(data["version"], 1)

    def test_missing_duplicate_and_conflicting_attribution(self):
        entry = {**ATTRIBUTION, "path": ["scripts/*.py"]}
        source = ["scripts/one.py"]
        self.assertEqual(list(coverage_issues(source, [entry])), [])
        self.assertIn("found 0", next(coverage_issues(["scripts/tests/one.py"], [entry])))
        self.assertIn("found 2", next(coverage_issues(source, [entry, entry])))
        for key in ATTRIBUTION:
            self.assertIn("unexpected", next(coverage_issues(source, [{**entry, key: "other"}])))

    def test_excluded_files_cannot_inherit_project_terms(self):
        names = EXCLUDED | {"LICENSE.md", "docs/guide.md", "third-party/src/lib.rs"}
        self.assertEqual(list(coverage_issues(names, [])), [])
        broad = {**ATTRIBUTION, "path": sorted(names)}
        self.assertEqual(len(list(coverage_issues(names, [broad]))), len(names))

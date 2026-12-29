"""Verify the shipped architecture summary against build and budget sources."""
from pathlib import Path
import re
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ArchitectureClaimsTests(unittest.TestCase):
    def test_workspace_ownership(self):
        manifest = tomllib.loads((ROOT / "rust/Cargo.toml").read_text())
        actual = sorted(Path(name).name for name in manifest["workspace"]["members"])
        doc = (ROOT / "docs/module-breakdown.md").read_text()
        current, separator, _ = doc.partition("## 2. Original design proposal")
        self.assertTrue(separator)
        names = re.findall(r"\x60((?:aetower-[a-z-]+|uniffi-bindgen-swift))\x60", current)
        self.assertEqual(sorted(names), actual)
        for path in re.findall(r"\x60((?:macos|scripts)/[^ \x60]+)\x60", current):
            self.assertTrue((ROOT / path).exists(), path)

    def test_history_and_performance_budgets(self):
        doc = (ROOT / "AADR.md").read_text()
        self.assertNotIn("History should be in-memory", doc)
        self.assertIn("seven-day", doc)
        self.assertIn("history.db", doc)
        self.assertNotIn("250 MB hard ceiling", doc)
        source = (ROOT / "rust/crates/aetower-core/src/bench.rs").read_text()
        for name, label in [
            ("collect_average_millis_max", "average collection"),
            ("identity_average_millis_max", "average identity"),
            ("total_p95_millis_max", "total p95"),
        ]:
            value = re.search(rf"{name}: (\d+)\.0,", source).group(1)
            self.assertIn(f"{label} at {value} ms", doc)
        bound = re.search(r"resident_memory_growth_bytes_max: (\d+) \* 1024 \* 1024", source).group(1)
        self.assertIn(f"resident memory growth at {bound} MiB", doc)

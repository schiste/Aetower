"""Both repository growth displays must subtract unsigned sizes before clamping."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
UNSAFE = re.compile(r"\bUInt64\(\s*abs\(|\bInt64\([^\n)]*\)\s*-\s*Int64\(")


class GrowthPolicyTests(unittest.TestCase):
    def test_shared_growth_policy(self):
        for file in ("StorageView", "RepositoryView", "RepositorySummaryModel"):
            with self.subTest(file=file):
                source = (UI / f"{file}.swift").read_text()
                issues = [n for n, line in enumerate(source.splitlines(), 1) if UNSAFE.search(line)]
                self.assertFalse(issues, f"{file}:{issues} use StorageByteGrowth")
                if file != "RepositoryView":
                    self.assertTrue("StorageByteGrowth.resolve(" in source, file)
                if file != "RepositorySummaryModel":
                    self.assertTrue("StorageByteGrowth.label(" in source, file)

    def test_unsafe_conversions(self):
        self.assertRegex("Int64(clamping: current) - Int64(clamping: old)", UNSAFE)
        self.assertRegex("UInt64(abs(growth))", UNSAFE)
        self.assertNotRegex("growth.magnitude", UNSAFE)

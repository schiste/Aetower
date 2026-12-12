from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/HistoryView.swift"
FORBIDDEN = re.compile(r"""\bUInt64\s*\((?!\s*(?:exactly|clamping):)""")


class HistoryNumericConversionsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: history numeric conversions: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("UInt64(max(0, sample))", FORBIDDEN)

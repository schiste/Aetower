"""Route event timestamps through the shared clock, preserve unrelated date formats."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
CONSTRUCTOR = re.compile(r"\bDateFormatter\s*\(")
# Distinct clocks, exported file names and legacy dates on disk.
EXCEPTIONS = {"ProcessOperatorPanel.swift", "HorizonGraph.swift", "ExportController.swift", "StorageRuntimeStorage.swift"}


def count(source):
    return sum(len(CONSTRUCTOR.findall(line.split("//", 1)[0])) for line in source.splitlines())


class EventFormattingTests(unittest.TestCase):
    def test_limit_date_formatters(self):
        issues = []
        for path in UI.rglob("*.swift"):
            budget = 2 if path.name == "EventTimeFormatter.swift" else int(path.name in EXCEPTIONS)
            if count(path.read_text()) > budget:
                issues.append(path.name)
        self.assertEqual(issues, [])

    def test_explicit_older_style(self):
        for name, style in (("AIAgentsView", "clock"), ("TimelineView", "weekdayAndClock")):
            source = (UI / f"{name}.swift").read_text()
            self.assertTrue(f"olderStyle: .{style}" in source, name)
            self.assertTrue("EventTimeFormatter.label(" in source, name)
            self.assertFalse('"just now"' in source, name)

    def test_synthetic_new_constructor(self):
        self.assertEqual(count("let f = DateFormatter  ()"), 1)
        self.assertEqual(count("ISO8601DateFormatter() // DateFormatter()"), 0)

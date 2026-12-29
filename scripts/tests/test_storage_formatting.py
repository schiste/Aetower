"""One decimal file formatter across Diagnostics and Storage, separate from binary monitor readouts."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
CONSTRUCTOR = re.compile(r"\bByteCountFormatter\s*[.(]")


def ad_hoc_formatters(source):
    return [n for n, line in enumerate(source.splitlines(), 1)
            if CONSTRUCTOR.search(line.partition("//")[0])]


class StorageFormattingTests(unittest.TestCase):
    def test_source(self):
        violations = {}
        for path in UI.rglob("*.swift"):
            lines = ad_hoc_formatters(path.read_text())
            budget = {"StorageHygieneModels.swift": 1, "MonitorFormatters.swift": 3}.get(path.name, 0)
            if len(lines) > budget:
                violations[path.name] = lines
        self.assertFalse(violations, "Use storageFileSize or the monitor binary formatters")
        diagnostics = (UI / "DiagnosticsView.swift").read_text()
        self.assertTrue("storageFileSizeDelta(" in diagnostics)
        self.assertTrue("storageFileSize(" in diagnostics)

    def test_synthetic_violation(self):
        self.assertEqual(ad_hoc_formatters("ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)"), [1])
        self.assertEqual(ad_hoc_formatters("// use ByteCountFormatter()\nByteCountFormatter ()"), [2])

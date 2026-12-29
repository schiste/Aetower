"""Keep native file launches out of the storage view and propagate launch errors."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
VIEW_VIOLATION = re.compile(
    r"\b(?:Process|NSTask)\s*(?:\(|\.\s*(?:init|run|launchedProcess)\b)"
    r"|/usr/bin/(?:opendiff|qlmanage)\b"
    r"|\btry\s*[?!]\s*StorageFileActions\b"
)
ADAPTER_LEAK = re.compile(r"\bimport\s+(?:SwiftUI|AppKit)\b|\btry\s*[?!]")


class StorageActionTests(unittest.TestCase):
    def test_view_delegates_file_launches(self):
        source = (UI / "StorageView.swift").read_text()
        for match in VIEW_VIOLATION.finditer(source):
            line = source.count("\n", 0, match.start()) + 1
            with self.subTest(line=line):
                self.fail(f"StorageView.swift:{line}: use StorageFileActions and handle errors ({match[0]})")

    def test_foundation_adapter_propagates_errors(self):
        self.assertNotRegex((UI / "StorageFileActions.swift").read_text(), ADAPTER_LEAK)

    def test_synthetic_violations(self):
        for sample in ("let p = Process()", "Foundation.Process.run(url)", "/usr/bin/qlmanage",
                       "try? StorageFileActions().quickLook(path: path)"):
            self.assertRegex(sample, VIEW_VIOLATION)
        for sample in ("import AppKit", "try? process.run()"):
            self.assertRegex(sample, ADAPTER_LEAK)
        self.assertNotRegex("try process.run()", ADAPTER_LEAK)
        self.assertNotRegex("try StorageFileActions().compare(paths)", VIEW_VIOLATION)

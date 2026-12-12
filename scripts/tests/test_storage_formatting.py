from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageView.swift"
FORBIDDEN = re.compile(r"""\bByteCountFormatter\s*[.(]""")


class StorageFormattingTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: storage formatting: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)", FORBIDDEN)

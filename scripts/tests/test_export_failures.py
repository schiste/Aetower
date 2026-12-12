from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/ExportController.swift"
FORBIDDEN = re.compile(r"""try\?\s+\w+\.write\s*\(|catch\s*\{\s*\}""")


class ExportFailuresTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: export failures: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("try? json.write(to: url)", FORBIDDEN)

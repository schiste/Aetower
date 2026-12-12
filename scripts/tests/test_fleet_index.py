from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/FleetService.swift"
FORBIDDEN = re.compile(r"""peers\s*\.first\s*\(\s*where:\s*\{\s*\$0\.id\s*==\s*name""")


class FleetIndexTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: fleet index: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("peers.first(where: { $0.id == name })", FORBIDDEN)

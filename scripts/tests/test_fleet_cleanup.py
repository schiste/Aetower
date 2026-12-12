from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/FleetService.swift"
FORBIDDEN = re.compile(r"""(?m)^\s*startAdvertising\(state: state\)\s*startBrowsing\(\)|(?s:\A(?!.*public func stop\(\).*incoming\.removeAll\(\).*listener\?\.cancel\(\).*browser\?\.cancel\(\).*pollTimer\?\.invalidate\(\)))""")


class FleetCleanupTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: fleet cleanup: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("startAdvertising(state: state)\nstartBrowsing()", FORBIDDEN)

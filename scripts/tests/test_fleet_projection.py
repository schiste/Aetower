from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/FleetService.swift"
FORBIDDEN = re.compile(r"""JSONSerialization\.jsonObject|String\(data:\s*data,\s*encoding:\s*\.utf8\)""")


class FleetProjectionTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: fleet projection: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("let json = try JSONSerialization.jsonObject(with: data)", FORBIDDEN)

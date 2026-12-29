"""Reject dynamic Swift forced unwraps, casts and try expressions in hand-written targets."""
from pathlib import Path
import re
import unittest


SOURCES = Path(__file__).resolve().parents[2] / "macos/Sources"
FIXED_HTTPS = re.compile(r'URL\(string: "https://[a-z0-9.-]+(?:/[\w./-]+)?"\)!')
FORCED = re.compile(r"(?:\b(?:try|as)|[\w)\]])!(?!=)")


def forced(line):
    return not line.lstrip().startswith("//") and FORCED.search(FIXED_HTTPS.sub("", line))


class NarrowingTests(unittest.TestCase):
    def test_application(self):
        issues = [f"{path.name}:{i}" for name in ("AetowerApp", "AetowerUI", "AetowerBridge")
                  for path in (SOURCES / name).rglob("*.swift")
                  for i, line in enumerate(path.read_text().splitlines(), 1) if forced(line)]
        self.assertFalse(issues, f"narrow the value first at {issues}")

    def test_force_forms(self):
        for line in ("baseAddress!", "try! parse()", "x as! Int", "items[0]!", 'URL(string: "https://\\(host)")!'):
            self.assertTrue(forced(line))
        for line in ('URL(string: "https://github.com")!', 'x != nil', '!enabled', 'try? read()'):
            self.assertFalse(forced(line))

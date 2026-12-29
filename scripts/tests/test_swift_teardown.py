"""XCTest teardown can cross actors. Keep non-Sendable suite instances local."""

from pathlib import Path
import re
import unittest


UI_TESTS = Path(__file__).resolve().parents[2] / "macos/Tests/AetowerUITests"
SUITE = re.compile(r"\b(?:let|var)\s+(\w+)\b[^=\n]*=[^\n]*\bUserDefaults\s*\(\s*suiteName:")
TEARDOWN = re.compile(r"\baddTeardownBlock\s*\(?\s*\{([^}]*)\}")


def captures(source):
    for block in TEARDOWN.finditer(source):
        for name in set(SUITE.findall(source, 0, block.start())):
            if re.search(rf"\b{re.escape(name)}\b", block[1]):
                yield source.count("\n", 0, block.start()) + 1, name


class SwiftTeardownTests(unittest.TestCase):
    def test_teardown_keeps_suite_instances_local(self):
        found = [
            f"{path.name}:{line} captures {name}"
            for path in sorted(UI_TESTS.rglob("*.swift"))
            for line, name in captures(path.read_text())
        ]
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_suite_capture(self):
        source = "let storage = UserDefaults(suiteName: name)!\n"
        bad = "addTeardownBlock {\n    storage.removePersistentDomain(forName: name)\n}"
        good = "addTeardownBlock { [name] in UserDefaults.standard.removePersistentDomain(forName: name) }"
        self.assertEqual(list(captures(source + bad)), [(2, "storage")])
        self.assertEqual(list(captures(source + good)), [])

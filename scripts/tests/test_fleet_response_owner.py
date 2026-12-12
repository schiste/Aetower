from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/FleetService.swift"
FORBIDDEN = re.compile(r"""(?s)connection\.receive\([^\n]*?(?:(?!activeConnections\[peerId\]\s*===\s*connection|\n    \}).)*?\bapplyRemoteSnapshot\(|private func applyRemoteSnapshot\([^{]*\{(?:(?!\n    \}).)*?activeConnections\.removeValue""")


class FleetResponseOwnerTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: fleet response owner: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("connection.receive(maximumLength: 1024) { self.applyRemoteSnapshot(body) }", FORBIDDEN)

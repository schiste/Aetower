from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/TimelineView.swift"
FORBIDDEN = re.compile(r"""let\s+(?:newest|oldest)EventID\s*=\s*events\.|(?s:\A(?!.*generation: state\.timelineGeneration))""")


class TimelineGenerationTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: timeline generation: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("let newestEventID = events.last?.id", FORBIDDEN)

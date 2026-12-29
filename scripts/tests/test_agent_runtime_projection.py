"""Use the ranked agent order and scan history only on revision changes."""

from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
VIEW = UI / "AIAgentsView.swift"
PROJECTION = UI / "AgentRuntimeProjection.swift"


def check_order(source):
    if re.search(r"\bmembers\s*\.\s*sort(?:ed)?\b", source):
        raise AssertionError("retain the input order of ranked group members")


def check_history(source):
    if re.search(r"historySnapshots\s*\.\s*suffix\s*\(", source):
        raise AssertionError("avoid scanning the history window per runtime group")
    if "state.historyRevision" not in source or "AgentRuntimeHistory()" not in source:
        raise AssertionError("key agent history by its published revision")


class AgentRuntimeProjectionTests(unittest.TestCase):
    def test_group_order(self):
        check_order(VIEW.read_text())
        check_order(PROJECTION.read_text())

    def test_revision_and_window(self):
        check_history(VIEW.read_text())
        model = PROJECTION.read_text()
        self.assertEqual(model.count(".suffix(24)"), 1)
        self.assertIn("groups.prefix(4)", model)
        self.assertIn("self.revision != revision", model)
        self.assertIn("self.owner !== owner", model)

    def test_rejects_repeated_work(self):
        with self.assertRaisesRegex(AssertionError, "input order"):
            check_order("agents: members.sorted { $0.friction > $1.friction }")
        with self.assertRaisesRegex(AssertionError, "history window"):
            check_history("groups.map { _ in state.historySnapshots.suffix(24) }")

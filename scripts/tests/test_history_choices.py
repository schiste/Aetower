"""Keep comparison formatting and sparkline construction off the live tick."""
import re
import unittest
from pathlib import Path

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def problems(view):
    for match in re.finditer(r"historySnapshots\s*\.(sorted|suffix|map)\b|var compareChoices:.*\{", view):
        yield (view.count("\n", 0, match.start()) + 1, match.group().strip())


class HistoryChoiceTests(unittest.TestCase):
    def test_comparison_uses_history_publications(self):
        view = (UI / "Chau7View.swift").read_text()
        self.assertEqual(list(problems(view)), [])
        self.assertIn(".onChange(of: historyKey, initial: true)", view)
        self.assertIn("revision: state.historyRevision", view)
        self.assertEqual(view.count("ForEach(history.choices)"), 2)
        state = (UI / "AppState.swift").read_text()
        self.assertRegex(state, r"historySnapshots: \[SystemSnapshot\] = \[\] \{\s*didSet \{ historyRevision &\+= 1")
        self.assertIn("pageResult.snapshots.sorted", state)
        self.assertIn("(uniqueOlder + previous).sorted", state)
        self.assertIn("self.historySnapshots = combined", state)
        self.assertNotIn("self.historySnapshots.sort", state)

    def test_flags_render_time_recomputation(self):
        self.assertEqual(len(list(problems("state.historySnapshots\n.sorted { $0.time < $1.time }"))), 1)

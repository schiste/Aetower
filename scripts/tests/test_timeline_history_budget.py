"""Guard the Timeline refresh path before compiling Swift."""

import re
import unittest
from pathlib import Path


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def issues(state, history):
    refresh = state.partition("func refreshRecentlyFinished(")[2].partition("\n    }")[0]
    if "loadHistoryRange(" in refresh + history:
        yield "do not hydrate the entire history window"
    if "recentlyFinishedTask.fetch(owner: self" not in refresh or "TimelineHistory." not in refresh:
        yield "own and replace each Timeline refresh"
    if "loadHistoryPageResult(" not in history or "beforeMillisExclusive:" not in history:
        yield "use the bounded history cursor"
    if not re.search(r"pageSize\s*=\s*(?:[1-9]|[12]\d|3[0-2])\b", history):
        yield "request at most 32 snapshots initially"
    for token in ("Task.isCancelled", "errorMessage", "component.kind != .adapterContext"):
        if token not in history:
            yield f"missing {token} check"


class TimelineHistoryBudgetTests(unittest.TestCase):
    def test_timeline_refresh(self):
        history = UI / "TimelineHistory.swift"
        found = list(issues((UI / "AppState.swift").read_text(), history.read_text() if history.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_range_fallback(self):
        state = "func refreshRecentlyFinished() { bridge.loadHistoryRange() }"
        self.assertIn("do not hydrate the entire history window", issues(state, ""))
        self.assertIn("do not hydrate the entire history window", issues("", "bridge.loadHistoryRange()"))

    def test_synthetic_unbounded_first_page(self):
        self.assertIn("request at most 32 snapshots initially", issues("", "let pageSize = 500"))

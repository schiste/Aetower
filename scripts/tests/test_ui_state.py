from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
FLAG = re.compile(
    r"@State\s+(?:private\s+)?var\s+\w*(?:is|has)"
    r"(?:loading|loaded|submitting|failed|error|success|pending|running|completed)\b"
    r"\s*(?::\s*Bool\b|=\s*(?:true|false)\b)", re.I
)


class UIStateTests(unittest.TestCase):
    def test_status_flags(self):
        for path in UI.rglob("*.swift"):
            source = path.read_text()
            if len(FLAG.findall(source)) < 3:
                continue
            for scope in re.split(r"(?m)^\s*(?:public |private )?(?:struct|class) ", source):
                self.assertLess(len(FLAG.findall(scope)), 3, f"{path}: use a lifecycle enum")

    def test_history_has_one_owner(self):
        history = (UI / "HistoryView.swift").read_text()
        self.assertNotIn("historyDerivedIsLoading", history)
        self.assertIn("current == task", history)

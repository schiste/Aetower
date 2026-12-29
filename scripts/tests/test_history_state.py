"""Check AppState request ownership and teardown."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
BYPASS = re.compile(r"\bhistory(?:IsLoading(?:More)?|LoadStatus|LoadError)\s*=(?!=)")


class HistoryStateTests(unittest.TestCase):
    def test_no_independent_lifecycle_writes(self):
        source = (UI / "AppState.swift").read_text()
        issues = [source.count("\n", 0, m.start()) + 1 for m in BYPASS.finditer(source)]
        self.assertFalse(issues, f"AppState.swift:{issues} use the history load phase")
        for method in ("loadHistory", "loadMoreHistory"):
            body = source.split(f"func {method}(", 1)[1].split("\n    }", 1)[0]
            callback = body.split("await MainActor.run {", 1)[1]
            self.assertRegex(callback, r"^\s*guard let self,\s*!Task\.isCancelled,\s*self\.historyLoadPhase\.owns\(")
        clear = source.split("func clearHistory()", 1)[1].split("\n    }", 1)[0]
        self.assertLess(clear.index("bridge.clearHistory()"), clear.index("cancelHistoryRequests()"))
        self.assertLess(clear.index("cancelHistoryRequests()"), clear.index("historySnapshots = []"))

    def test_detects_status_side_channels(self):
        for example in ("historyIsLoading = false", "self.historyIsLoadingMore=true", "historyLoadError = nil"):
            self.assertRegex(example, BYPASS)
        self.assertNotRegex("historyIsLoading == true", BYPASS)

    def test_stop_releases_scan_state(self):
        stop = (UI / "AppState.swift").read_text().split("storageScanController.stop()", 1)[1].split("\n    }", 1)[0]
        self.assertIn("storageHygieneIsLoading = false", stop)
        self.assertIn("storageScanJob = nil", stop)

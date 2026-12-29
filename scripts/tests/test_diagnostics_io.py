"""Do not run synchronous diagnostics readers inline on the UI actor."""
from pathlib import Path
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_diagnostics(app, runner):
    task = app.split("diagnosticsLoadTask = Task(", 1)[1].split("self.diagnosticsLoadTask = nil", 1)[0]
    if "DiagnosticsReads.load(" not in task or "async let" not in runner:
        raise AssertionError("overlap the independent log and bridge reads off the UI actor")
    if "Task.isCancelled" not in task or "Task.isCancelled" not in runner:
        raise AssertionError("cancel stale reads before publishing")


class DiagnosticsIOTests(unittest.TestCase):
    def test_diagnostics(self):
        file = UI / "DiagnosticsReads.swift"
        check_diagnostics((UI / "AppState.swift").read_text(), file.read_text() if file.exists() else "")

    def test_rejects_serial(self):
        with self.assertRaisesRegex(AssertionError, "overlap"):
            check_diagnostics("diagnosticsLoadTask = Task(priority: .utility) { read(); scan() }", "")

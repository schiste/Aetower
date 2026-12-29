"""The app has one monitor and one termination hook for all windows."""
from pathlib import Path
import re
import unittest


APP = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerApp/AetowerApp.swift"


def violations(source):
    checks = {
        "discarded observer": r"\.addObserver\s*\(",
        "cancelled window can start": r"try\?\s+await\s+Task\.sleep",
        "unconditional stop": r"\.onDisappear\s*\{\s*state\.stop\(",
    }
    return [label for label, pattern in checks.items() if re.search(pattern, source)]


class WindowLifetimeTests(unittest.TestCase):
    def test_window_lifetime(self):
        source = APP.read_text()
        self.assertEqual(violations(source), [])
        self.assertEqual(source.count("func applicationWillTerminate("), 1)
        for hook in ("windows.appear(", "windows.disappear(", "windows.terminate()", "stopLocalMcpServer()"):
            self.assertTrue(hook in source, hook)

    def test_two_windows_cannot_stop_each_other(self):
        self.assertEqual(violations(".onDisappear { state.stop() }"), ["unconditional stop"])
        self.assertEqual(violations("try? await Task.sleep(for: delay)"), ["cancelled window can start"])

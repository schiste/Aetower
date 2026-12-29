"""Captured command streams need a deadline and a single owner."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
RAW_CAPTURE = re.compile(r"\b(?:Pipe|readDataToEndOfFile|waitUntilExit)\s*\(")


def check_client(path, source):
    lines = [1 + source.count("\n", 0, m.start()) for m in RAW_CAPTURE.finditer(source)]
    if lines or "CommandCapture.run(" not in source:
        raise AssertionError(f"{path}:{lines} route captured output through CommandCapture.run")


class SwiftCaptureTests(unittest.TestCase):
    def test_browser(self):
        name = "BrowserTabAutomation.swift"
        check_client(name, (UI / name).read_text())

    def test_capture_owns_timeout_and_reaping(self):
        path = UI / "CommandCapture.swift"
        self.assertTrue(path.is_file(), "missing bounded command owner")
        source = path.read_text()
        for token in ("O_NONBLOCK", "waitpid(", "SIGKILL", "streamLimit", "deadline"):
            self.assertTrue(token in source, f"capture missing {token}")
        self.assertIsNone(re.search(r"\b(?:readDataToEndOfFile|waitUntilExit)\s*\(", source))

    def test_rejects_raw_pipes_even_alongside_safe_capture(self):
        for expression in ("Pipe()", "handle.readDataToEndOfFile()", "process.waitUntilExit()"):
            with self.assertRaisesRegex(AssertionError, "route captured output"):
                check_client("unsafe.swift", "CommandCapture.run()\n" + expression)

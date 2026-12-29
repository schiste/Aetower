"""Screen FSEvents callback ownership and stream startup before Swift builds."""

import re
import unittest
from pathlib import Path


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageRootChangeMonitor.swift"


def check_callback(code):
    if "Unmanaged" in code or not re.search(r"FSEventStreamCreate\(\s*kCFAllocatorDefault, callback, nil,", code):
        raise AssertionError("FSEvents must not carry a monitor pointer into queued callbacks")


def check_start(code):
    before, _, after = code.partition("guard startStream(stream) else")
    if "watchedRoots = normalized" in before or "self.stream = stream" in before or not after.startswith(
        " { FSEventStreamInvalidate(stream) FSEventStreamRelease(stream) return }"
    ):
        raise AssertionError("release failed starts before publishing the stream or its roots")


class FSEventLifetimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        monitor = SOURCE.read_text().split("final class StorageRootChangeMonitor", 1)[1]
        cls.code = " ".join(re.sub(r"//[^\n]*", "", monitor).split())

    def test_stateless_callback(self):
        check_callback(self.code)

    def test_start_failure(self):
        check_start(self.code)
        self.assertIn("FSEventStreamStart(", self.code)

    def test_deinit_stops_active_stream(self):
        self.assertIn("deinit { stop() }", self.code)
        self.assertIn("FSEventStreamStop(stream) FSEventStreamInvalidate(stream) "
                      "FSEventStreamRelease(stream) self.stream = nil watchedRoots = []", self.code)

    def test_rejects_borrowed_owner_and_ignored_failure(self):
        with self.assertRaisesRegex(AssertionError, "monitor pointer"):
            check_callback("info: Unmanaged.passUnretained(self).toOpaque()")
        with self.assertRaisesRegex(AssertionError, "release failed starts"):
            check_start("self.stream = stream FSEventStreamStart(stream)")

from pathlib import Path
import re
import unittest


MAC = Path(__file__).resolve().parents[2] / "macos"


def check_worker(source):
    worker = source.split("task = Task.detached", 1)[-1].split("func stop()", 1)[0]
    if not re.search(r"Task\.isCancelled\s*\?\s*nil\s*:\s*scan\(pids\)", worker):
        raise AssertionError("cancel queued scans before native work")
    if "Task.isCancelled ? nil : result" not in worker or "self.generation == generation" not in source:
        raise AssertionError("reject late native results")


class MonitorLifetime(unittest.TestCase):
    def test_worker(self):
        source = (MAC / "Sources/AetowerUI/ProcessResponsiveness.swift").read_text()
        check_worker(source)
        with self.assertRaisesRegex(AssertionError, "queued"):
            check_worker(source.replace("Task.isCancelled ? nil : scan(pids)", "scan(pids)"))
        tests = (MAC / "Tests/AetowerUITests/ProcessResponsivenessTests.swift").read_text()
        self.assertNotIn("Task.yield()", tests)

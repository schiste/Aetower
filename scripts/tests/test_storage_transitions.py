"""A single publisher orders poll and control replies until the scan settles."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_scan(source):
    cancel = re.search(r"(?ms)^    func cancel\(\) \{(.*?)^    \}", source)
    if not cancel or re.search(r"pollTask\s*\??\.\s*cancel\(|\bstop\(", cancel[1]):
        raise AssertionError("StorageScanController.cancel must keep polling until the backend settles")
    if len(re.findall(r"\bStorageScanMainActorPublisher\s*\(", source)) != 1:
        raise AssertionError("Poll and control requests must share one publisher per run")
    if re.search(r'\.status\s*[!=]=\s*"(?:complete|failed|cancelled)"', source):
        raise AssertionError("Handle terminal wire statuses in StorageScanPhase")


class StorageTransitionTests(unittest.TestCase):
    def test_controller(self):
        check_scan((UI / "StorageScanController.swift").read_text())

    def test_exhaustive_polling(self):
        source = (UI / "StorageScanController.swift").read_text()
        switch = re.search(r"(?ms)^([ \t]*)switch await publisher\.phase \{(.*?)^\1\}", source)
        self.assertIsNotNone(switch, "Use an exhaustive switch over the scan phase")
        self.assertNotRegex(switch[2], r"\bdefault\s*:")

    def test_regressions(self):
        shared = "let publisher = StorageScanMainActorPublisher(sink)\n"
        request = "    func cancel() {\n        send(.cancel)\n    }\n"
        check_scan(shared + request)
        for sample in (
            shared + request.replace("send(.cancel)", "pollTask?.cancel()"),
            shared + request + shared,
            shared + request + 'if job.status == "complete" {}',
        ):
            with self.assertRaises(AssertionError):
                check_scan(sample)
